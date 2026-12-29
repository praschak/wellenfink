#include <libproc.h>
#include <stdint.h>
#include <sys/resource.h>
#include <unistd.h>

extern "C" int apollo_benchmark_physical_footprint(
    uint64_t *current, uint64_t *lifetimeMaximum, uint64_t *intervalMaximum
) {
    if (!current || !lifetimeMaximum || !intervalMaximum) {
        return -1;
    }
    rusage_info_v4 info{};
    const int status = proc_pid_rusage(
        getpid(), RUSAGE_INFO_V4, reinterpret_cast<rusage_info_t *>(&info)
    );
    if (status != 0) {
        return status;
    }
    *current = info.ri_phys_footprint;
    *lifetimeMaximum = info.ri_lifetime_max_phys_footprint;
    *intervalMaximum = info.ri_interval_max_phys_footprint;
    return 0;
}
