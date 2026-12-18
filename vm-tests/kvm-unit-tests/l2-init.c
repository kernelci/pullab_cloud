// Authors: Norbert Manthey <nmanthey@amazon.de>
// Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
// SPDX-License-Identifier: Apache-2.0

// Minimal /init for the L2 guest booted by run-02-kvm-unit-tests.sh.
//
// It runs as PID 1 from an initramfs, reports what the guest kernel sees
// (online CPUs, memory, kernel release), touches a buffer so guest page faults
// go through the nested EPT path, prints one result line on the serial console
// and powers the guest off. The host side parses the result line.

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/reboot.h>
#include <sys/utsname.h>
#include <unistd.h>

#define TOUCH_MB 64

static long mem_total_kb(void)
{
    char line[256];
    long kb = -1;
    FILE *f = fopen("/proc/meminfo", "r");

    if (!f)
        return -1;
    while (fgets(line, sizeof(line), f)) {
        if (sscanf(line, "MemTotal: %ld kB", &kb) == 1)
            break;
    }
    fclose(f);
    return kb;
}

// Write and read back TOUCH_MB of memory; returns 0 when the data is intact.
// The volatile pointer keeps -O2 from dropping the accesses.
static int touch_memory(void)
{
    size_t len = (size_t)TOUCH_MB << 20;
    volatile unsigned char *buf = malloc(len);
    size_t i;

    if (!buf)
        return -1;
    for (i = 0; i < len; i++)
        buf[i] = (unsigned char)(i * 31u);
    for (i = 0; i < len; i++) {
        if (buf[i] != (unsigned char)(i * 31u)) {
            free((void *)buf);
            return -1;
        }
    }
    free((void *)buf);
    return 0;
}

int main(void)
{
    struct utsname uts;
    long cpus;
    long mem_kb;

    // The initramfs carries no device nodes, so the kernel could not open an
    // initial console for us. Mount devtmpfs and attach stdout to the console.
    mount("devtmpfs", "/dev", "devtmpfs", 0, NULL);
    if (!freopen("/dev/console", "w", stdout))
        return 1;
    mount("proc", "/proc", "proc", 0, NULL);
    mount("sysfs", "/sys", "sysfs", 0, NULL);

    if (uname(&uts) != 0)
        strcpy(uts.release, "unknown");
    cpus = sysconf(_SC_NPROCESSORS_ONLN);
    mem_kb = mem_total_kb();

    if (cpus < 1 || mem_kb < 1)
        printf("L2-BOOT-FAIL reason=no-cpu-or-mem cpus=%ld mem_kb=%ld\n", cpus, mem_kb);
    else if (touch_memory() != 0)
        printf("L2-BOOT-FAIL reason=memory-check cpus=%ld mem_kb=%ld\n", cpus, mem_kb);
    else
        printf("L2-BOOT-OK cpus=%ld mem_kb=%ld kernel=%s\n", cpus, mem_kb, uts.release);
    fflush(stdout);

    sync();
    reboot(RB_POWER_OFF);
    return 0;
}
