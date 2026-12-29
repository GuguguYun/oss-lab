// SPDX-License-Identifier: LGPL-2.1-or-later
/*
 * For each module in a list: its number of __versions entries and the cost of
 * kmod_module_get_dependency_symbols() once the ELF is loaded, i.e. what
 * kmod_elf_get_dependency_symbols() costs depmod for that module.
 *
 * usage: versions-bench <list> time   -> path nver ndeps ns/call ins/call load_ns
 *        versions-bench <list> once   -> path nver ndeps (one call per module,
 *                                        one callgrind dump per call)
 */
#define _GNU_SOURCE
#include <errno.h>
#include <inttypes.h>
#include <libkmod.h>
#include <linux/perf_event.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>
#include <valgrind/callgrind.h>

static uint64_t now_ns(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1000000000ull + ts.tv_nsec;
}

static int perf_open(uint64_t config)
{
	struct perf_event_attr a;

	memset(&a, 0, sizeof(a));
	a.type = PERF_TYPE_HARDWARE;
	a.size = sizeof(a);
	a.config = config;
	a.disabled = 1;
	a.exclude_kernel = 1;
	a.exclude_hv = 1;
	return syscall(SYS_perf_event_open, &a, 0, -1, -1, 0);
}

static int depsyms(struct kmod_module *mod)
{
	struct kmod_list *l = NULL;
	int n = kmod_module_get_dependency_symbols(mod, &l);

	kmod_module_dependency_symbols_free_list(l);
	return n;
}

int main(int argc, char **argv)
{
	struct kmod_ctx *ctx;
	char path[4096];
	int once, fd_ins = -1;
	FILE *f;

	if (argc < 3)
		return 2;
	once = strcmp(argv[2], "once") == 0;
	f = fopen(argv[1], "r");
	ctx = kmod_new(NULL, NULL);
	if (f == NULL || ctx == NULL)
		return 1;
	if (!once) {
		fd_ins = perf_open(PERF_COUNT_HW_INSTRUCTIONS);
		fprintf(stderr, "perf instructions counter: %s\n",
			fd_ins >= 0 ? "available" : strerror(errno));
	}

	while (fgets(path, sizeof(path), f)) {
		struct kmod_module *mod;
		struct kmod_list *vl = NULL;
		uint64_t t0, load_ns, best = UINT64_MAX;
		long long ins = -1;
		int nver, n, k, b;

		path[strcspn(path, "\n")] = '\0';
		if (kmod_module_new_from_path(ctx, path, &mod) < 0) {
			printf("%s\tERR\n", path);
			continue;
		}

		t0 = now_ns();
		nver = kmod_module_get_versions(mod, &vl); /* loads the ELF */
		load_ns = now_ns() - t0;
		kmod_module_versions_free_list(vl);

		if (once) {
			/* run with callgrind --collect-atstart=no: one dump per module */
			CALLGRIND_TOGGLE_COLLECT;
			n = depsyms(mod);
			CALLGRIND_TOGGLE_COLLECT;
			CALLGRIND_DUMP_STATS;
			printf("%s\t%d\t%d\n", path, nver, n);
			kmod_module_unref(mod);
			continue;
		}

		n = depsyms(mod);
		/* batches of k calls that take at least 200 us */
		for (k = 1; k < (1 << 20); k *= 2) {
			int i;

			t0 = now_ns();
			for (i = 0; i < k; i++)
				depsyms(mod);
			if (now_ns() - t0 >= 200000)
				break;
		}
		for (b = 0; b < 7; b++) {
			uint64_t d;
			int i;

			if (fd_ins >= 0) {
				ioctl(fd_ins, PERF_EVENT_IOC_RESET, 0);
				ioctl(fd_ins, PERF_EVENT_IOC_ENABLE, 0);
			}
			t0 = now_ns();
			for (i = 0; i < k; i++)
				depsyms(mod);
			d = now_ns() - t0;
			if (fd_ins >= 0) {
				long long c;

				ioctl(fd_ins, PERF_EVENT_IOC_DISABLE, 0);
				if (read(fd_ins, &c, sizeof(c)) == sizeof(c) &&
				    (ins < 0 || c / k < ins))
					ins = c / k;
			}
			if (d < best)
				best = d;
		}
		printf("%s\t%d\t%d\t%.1f\t%lld\t%" PRIu64 "\n", path, nver, n,
		       (double)best / k, ins, load_ns);
		kmod_module_unref(mod);
	}
	return 0;
}
