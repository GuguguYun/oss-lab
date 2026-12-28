// LD_PRELOAD shim: answer the Landlock ABI version query with
// $FAKE_LANDLOCK_ABI; every other syscall() goes to libc.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdarg.h>
#include <stdlib.h>
#include <sys/syscall.h>

long syscall(long nr, ...) {
	static long (*real)(long, ...);
	long a[6];
	va_list ap;

	va_start(ap, nr);
	for (int i = 0; i < 6; i++)
		a[i] = va_arg(ap, long);
	va_end(ap);

	if (!real)
		real = (long (*)(long, ...))dlsym(RTLD_NEXT, "syscall");

	// landlock_create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION)
	if (nr == SYS_landlock_create_ruleset && a[0] == 0 && a[1] == 0 && a[2] == 1) {
		const char *v = getenv("FAKE_LANDLOCK_ABI");
		if (v)
			return atol(v);
	}
	return real(nr, a[0], a[1], a[2], a[3], a[4], a[5]);
}
