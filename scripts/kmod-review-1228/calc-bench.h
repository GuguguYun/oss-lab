/*
 * Measurement only: included into tools/depmod.c after its own includes, and
 * the call to index_calculate_size() in index_write() is renamed to
 * index_calculate_size_bench(). Each call prints wall time (and user-space
 * instructions / cycles if perf counters are available) to stderr, and under
 * callgrind --instr-atstart=no only the call is instrumented, with one dump
 * per call.
 */
#include <linux/perf_event.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <time.h>
#include <valgrind/callgrind.h>

static int bench_fd[2] = { -2, -2 };
static struct timespec bench_t0;

static void bench_begin(void)
{
	int i;

	if (bench_fd[0] == -2) {
		for (i = 0; i < 2; i++) {
			struct perf_event_attr a;

			memset(&a, 0, sizeof(a));
			a.type = PERF_TYPE_HARDWARE;
			a.size = sizeof(a);
			a.config = i ? PERF_COUNT_HW_CPU_CYCLES : PERF_COUNT_HW_INSTRUCTIONS;
			a.disabled = 1;
			a.exclude_kernel = 1;
			a.exclude_hv = 1;
			bench_fd[i] = syscall(SYS_perf_event_open, &a, 0, -1, -1, 0);
		}
	}
	for (i = 0; i < 2; i++) {
		if (bench_fd[i] >= 0) {
			ioctl(bench_fd[i], PERF_EVENT_IOC_RESET, 0);
			ioctl(bench_fd[i], PERF_EVENT_IOC_ENABLE, 0);
		}
	}
	clock_gettime(CLOCK_MONOTONIC, &bench_t0);
	CALLGRIND_START_INSTRUMENTATION;
}

static void bench_end(void)
{
	struct timespec t1;
	long long c[2] = { -1, -1 };
	int i;

	CALLGRIND_STOP_INSTRUMENTATION;
	clock_gettime(CLOCK_MONOTONIC, &t1);
	for (i = 0; i < 2; i++) {
		if (bench_fd[i] >= 0) {
			ioctl(bench_fd[i], PERF_EVENT_IOC_DISABLE, 0);
			if (read(bench_fd[i], &c[i], sizeof(c[i])) != sizeof(c[i]))
				c[i] = -1;
		}
	}
	CALLGRIND_DUMP_STATS_AT("index_calculate_size");
	fprintf(stderr, "calcbench ns=%lld ins=%lld cyc=%lld\n",
		(long long)(t1.tv_sec - bench_t0.tv_sec) * 1000000000LL +
			(t1.tv_nsec - bench_t0.tv_nsec),
		c[0], c[1]);
}

#define index_calculate_size_bench(...)                               \
	({                                                            \
		bench_begin();                                        \
		__auto_type bench_r_ = index_calculate_size(__VA_ARGS__); \
		bench_end();                                          \
		bench_r_;                                             \
	})
