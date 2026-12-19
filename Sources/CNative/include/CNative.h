#ifndef CARETAKER_CNATIVE_H
#define CARETAKER_CNATIVE_H

// Narrow native boundary: numeric process and system accounting only.
// No arguments, environments, paths or descriptors are read.

#include <stdint.h>

#define CN_MAX_PIDS 32768
#define CN_NAME_BYTES 17
// errno values 0..CN_ERRNO_SLOTS-2 count in their own slot; larger values
// count in the last slot.
#define CN_ERRNO_SLOTS 128

typedef struct {
    int32_t pid;
    int32_t ppid;
    uint32_t uid;
    uint64_t start_tvsec;
    uint64_t start_tvusec;
    uint64_t start_abstime;
    uint64_t user_time;            // Mach absolute-time units, not nanoseconds
    uint64_t system_time;          // Mach absolute-time units, not nanoseconds
    uint64_t phys_footprint;       // bytes
    uint64_t resident_size;        // bytes
    uint64_t diskio_bytes_written; // bytes, process I/O accounting
    uint64_t logical_writes;       // bytes, internal-storage logical ledger
    uint64_t sample_abstime;       // mach_absolute_time after rusage
    char name[CN_NAME_BYTES];      // NUL-terminated short BSD name
} cn_process;

typedef enum {
    CN_STAGE_SHORT_INFO = 0,
    CN_STAGE_BSD_INFO_BEFORE = 1,
    CN_STAGE_RUSAGE = 2,
    CN_STAGE_BSD_INFO_AFTER = 3,
    CN_STAGE_COUNT = 4
} cn_stage;

typedef struct {
    uint32_t errno_counts[CN_ERRNO_SLOTS];
    uint32_t short_reads; // call returned a positive but incomplete size
} cn_stage_errors;

typedef struct {
    uint32_t enumerated;          // PID entries returned by proc_listpids
    uint32_t sampled;             // same-user rows with a full record
    uint32_t skipped_other_user;  // short info succeeded, other UID; no detail call made
    uint32_t inaccessible;        // a call failed with EPERM or EACCES
    uint32_t vanished;            // a call failed with ESRCH
    uint32_t identity_race;       // PID, UID or start time changed during the row
    uint32_t other_errors;        // any other failure, including short reads
    uint32_t inventory_saturated; // 1 when the PID buffer filled: inventory incomplete
    uint32_t pid_capacity;
    cn_stage_errors stages[CN_STAGE_COUNT];
} cn_coverage;

typedef struct {
    int32_t page_size_status;     // kern_return_t
    uint64_t page_size;           // bytes
    int32_t vm_status;            // kern_return_t
    uint64_t swapins;             // pages, lifetime
    uint64_t swapouts;            // pages, lifetime
    uint64_t compressor_pages;    // pages occupied by the compressor
    int32_t cpu_status;           // kern_return_t
    uint32_t cpu_ticks[4];        // user, system, idle, nice
    int32_t swap_errno;           // 0 on success
    uint64_t swap_used_bytes;
    int32_t statfs_errno;         // 0 on success, for "/"
    uint64_t statfs_bavail;       // blocks available to non-superuser
    uint64_t statfs_bsize;        // bytes per block
    int32_t host_port_valid;      // 0 when mach_host_self failed
} cn_system;

typedef enum {
    CN_OK = 0,
    CN_FATAL_TIMEBASE = 1,
    CN_FATAL_ENUMERATION = 2,
    CN_FATAL_ALLOCATION = 3
} cn_status;

typedef struct {
    uint32_t timebase_numer;
    uint32_t timebase_denom;
    uint64_t boundary_absolute;   // mach_absolute_time at sample start
    uint64_t boundary_continuous; // mach_continuous_time at sample start
    uint64_t collection_wall_abs; // Mach units spent inside cn_collect
    uint64_t collection_thread_cpu_ns; // calling-thread CPU inside cn_collect
    int32_t fatal_errno;
    cn_coverage coverage;
    cn_system system;
    uint32_t process_count;
    cn_process *processes;        // owned; release with cn_release
} cn_snapshot;

// Fills *out. On CN_OK, out->processes must be released with cn_release.
// On any fatal status, nothing remains allocated.
cn_status cn_collect(cn_snapshot *out);
void cn_release(cn_snapshot *snapshot);

#endif
