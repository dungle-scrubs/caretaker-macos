#include "CNative.h"

#include <errno.h>
#include <libproc.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

typedef enum { ROW_OK, ROW_FAILED } row_result;

static void count_errno(cn_stage_errors *stage, int err) {
    int slot = (err >= 0 && err < CN_ERRNO_SLOTS - 1) ? err : CN_ERRNO_SLOTS - 1;
    stage->errno_counts[slot]++;
}

// Records a failed call under its stage and classifies the row.
static void fail_row(cn_coverage *coverage, cn_stage stage, int returned, int err) {
    if (returned > 0) {
        coverage->stages[stage].short_reads++;
        coverage->other_errors++;
        return;
    }
    count_errno(&coverage->stages[stage], err);
    if (err == ESRCH) coverage->vanished++;
    else if (err == EPERM || err == EACCES) coverage->inaccessible++;
    else coverage->other_errors++;
}

static row_result full_info(pid_t pid, cn_coverage *coverage, cn_stage stage, struct proc_bsdinfo *info) {
    errno = 0;
    int got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, info, sizeof(*info));
    if (got != (int)sizeof(*info)) {
        fail_row(coverage, stage, got, errno);
        return ROW_FAILED;
    }
    return ROW_OK;
}

static void sample_process(pid_t pid, uid_t euid, cn_snapshot *out) {
    cn_coverage *coverage = &out->coverage;
    struct proc_bsdshortinfo short_info;
    errno = 0;
    int got = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &short_info, sizeof(short_info));
    if (got != (int)sizeof(short_info)) {
        fail_row(coverage, CN_STAGE_SHORT_INFO, got, errno);
        return;
    }
    if (short_info.pbsi_uid != euid) {
        coverage->skipped_other_user++;
        return;
    }

    struct proc_bsdinfo before, after;
    if (full_info(pid, coverage, CN_STAGE_BSD_INFO_BEFORE, &before) != ROW_OK) return;
    if (before.pbi_uid != euid || (pid_t)before.pbi_pid != pid) {
        coverage->identity_race++;
        return;
    }

    struct rusage_info_v4 usage;
    memset(&usage, 0, sizeof(usage));
    errno = 0;
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, (rusage_info_t *)&usage) != 0) {
        fail_row(coverage, CN_STAGE_RUSAGE, 0, errno);
        return;
    }
    uint64_t stamp = mach_absolute_time();

    if (full_info(pid, coverage, CN_STAGE_BSD_INFO_AFTER, &after) != ROW_OK) return;
    if (after.pbi_uid != before.pbi_uid || after.pbi_pid != before.pbi_pid ||
        after.pbi_start_tvsec != before.pbi_start_tvsec ||
        after.pbi_start_tvusec != before.pbi_start_tvusec) {
        coverage->identity_race++;
        return;
    }

    coverage->sampled++;
    cn_process *row = &out->processes[out->process_count++];
    row->pid = (int32_t)after.pbi_pid;
    row->ppid = (int32_t)after.pbi_ppid;
    row->uid = after.pbi_uid;
    row->start_tvsec = after.pbi_start_tvsec;
    row->start_tvusec = after.pbi_start_tvusec;
    row->start_abstime = usage.ri_proc_start_abstime;
    row->user_time = usage.ri_user_time;
    row->system_time = usage.ri_system_time;
    row->phys_footprint = usage.ri_phys_footprint;
    row->resident_size = usage.ri_resident_size;
    row->diskio_bytes_written = usage.ri_diskio_byteswritten;
    row->logical_writes = usage.ri_logical_writes;
    row->sample_abstime = stamp;
    size_t length = strnlen(after.pbi_comm, sizeof(after.pbi_comm));
    if (length > CN_NAME_BYTES - 1) length = CN_NAME_BYTES - 1;
    memcpy(row->name, after.pbi_comm, length);
    row->name[length] = '\0';
}

static void sample_system(cn_system *system) {
    host_t host = mach_host_self();
    system->host_port_valid = host != MACH_PORT_NULL;
    if (host != MACH_PORT_NULL) {
        vm_size_t page_size = 0;
        system->page_size_status = host_page_size(host, &page_size);
        system->page_size = page_size;

        vm_statistics64_data_t vm;
        memset(&vm, 0, sizeof(vm));
        mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
        system->vm_status = host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &count);
        system->swapins = vm.swapins;
        system->swapouts = vm.swapouts;
        system->compressor_pages = vm.compressor_page_count;

        host_cpu_load_info_data_t load;
        memset(&load, 0, sizeof(load));
        count = HOST_CPU_LOAD_INFO_COUNT;
        system->cpu_status = host_statistics(host, HOST_CPU_LOAD_INFO, (host_info_t)&load, &count);
        system->cpu_ticks[0] = load.cpu_ticks[CPU_STATE_USER];
        system->cpu_ticks[1] = load.cpu_ticks[CPU_STATE_SYSTEM];
        system->cpu_ticks[2] = load.cpu_ticks[CPU_STATE_IDLE];
        system->cpu_ticks[3] = load.cpu_ticks[CPU_STATE_NICE];

        mach_port_deallocate(mach_task_self(), host);
    }

    struct xsw_usage swap;
    memset(&swap, 0, sizeof(swap));
    size_t length = sizeof(swap);
    system->swap_errno = sysctlbyname("vm.swapusage", &swap, &length, NULL, 0) == 0 ? 0 : errno;
    system->swap_used_bytes = swap.xsu_used;

    struct statfs fs;
    memset(&fs, 0, sizeof(fs));
    system->statfs_errno = statfs("/", &fs) == 0 ? 0 : errno;
    system->statfs_bavail = fs.f_bavail;
    system->statfs_bsize = fs.f_bsize;
}

cn_status cn_collect(cn_snapshot *out) {
    memset(out, 0, sizeof(*out));
    uint64_t cpu_start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID);
    out->boundary_absolute = mach_absolute_time();
    out->boundary_continuous = mach_continuous_time();

    mach_timebase_info_data_t timebase = {0, 0};
    if (mach_timebase_info(&timebase) != KERN_SUCCESS || timebase.denom == 0 || timebase.numer == 0) {
        return CN_FATAL_TIMEBASE;
    }
    out->timebase_numer = timebase.numer;
    out->timebase_denom = timebase.denom;

    pid_t *pids = calloc(CN_MAX_PIDS, sizeof(pid_t));
    if (!pids) {
        out->fatal_errno = ENOMEM;
        return CN_FATAL_ALLOCATION;
    }
    errno = 0;
    int bytes = proc_listpids(PROC_ALL_PIDS, 0, pids, CN_MAX_PIDS * (int)sizeof(pid_t));
    if (bytes <= 0) {
        out->fatal_errno = errno;
        free(pids);
        return CN_FATAL_ENUMERATION;
    }
    uint32_t count = (uint32_t)bytes / sizeof(pid_t);
    out->coverage.pid_capacity = CN_MAX_PIDS;
    out->coverage.enumerated = count;
    // A full buffer cannot prove that no further PIDs existed.
    out->coverage.inventory_saturated = count >= CN_MAX_PIDS;

    out->processes = calloc(count, sizeof(cn_process));
    if (!out->processes) {
        free(pids);
        memset(out, 0, sizeof(*out));
        out->fatal_errno = ENOMEM;
        return CN_FATAL_ALLOCATION;
    }

    uid_t euid = geteuid();
    for (uint32_t i = 0; i < count; i++) sample_process(pids[i], euid, out);
    free(pids);

    sample_system(&out->system);
    out->collection_wall_abs = mach_absolute_time() - out->boundary_absolute;
    out->collection_thread_cpu_ns = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpu_start;
    return CN_OK;
}

void cn_release(cn_snapshot *snapshot) {
    free(snapshot->processes);
    snapshot->processes = NULL;
    snapshot->process_count = 0;
}
