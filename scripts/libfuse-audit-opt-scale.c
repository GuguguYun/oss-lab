/*
 * Scale and edge-case driver for libfuse option parsing.
 *
 *   opt-scale <mode> <n>
 *
 * Builds an argument vector in memory (so it is not limited by ARG_MAX),
 * parses it, and prints one line: "<mode> <n> <seconds> <maxrss_kb> <rc>".
 *
 * Modes:
 *   group     prog -o a,a,...,a                 (n options in one -o)
 *   multi     prog -oa -oa ... -oa              (n separate -o arguments)
 *   cmdline   fuse_parse_cmdline(prog -o a,...,a /tmp)
 *   cmdmulti  fuse_parse_cmdline(prog -oa ... -oa /tmp)
 *   big       prog -o <one option of n bytes>
 *   esc       prog -o a\,a\,...                 (n escaped commas, one option)
 *   octal     prog -o \101\101...               (n octal escapes)
 *   commas    prog -o ,,,,...                   (n empty options)
 *   addarg    fuse_opt_add_arg() n times
 *   addopt    fuse_opt_add_opt() n times
 *   addesc    fuse_opt_add_opt_escaped() n times with "a,b\\c"
 *   edge      a fixed list of odd inputs through fuse_parse_cmdline (n unused)
 */
#define FUSE_USE_VERSION 319
#define _GNU_SOURCE
#include <fuse.h>
#include <fuse_lowlevel.h>
#include <fuse_opt.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/resource.h>

static double now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static long maxrss(void)
{
	struct rusage ru;

	getrusage(RUSAGE_SELF, &ru);
	return ru.ru_maxrss;
}

static char *repeat(const char *unit, const char *sep, long n)
{
	size_t ul = strlen(unit), sl = strlen(sep);
	char *s = malloc(n * (ul + sl) + 1), *p = s;

	for (long i = 0; i < n; i++) {
		if (i && sl) {
			memcpy(p, sep, sl);
			p += sl;
		}
		memcpy(p, unit, ul);
		p += ul;
	}
	*p = '\0';
	return s;
}

static const struct fuse_opt no_opts[] = { FUSE_OPT_END };

static int parse_plain(int argc, char **argv)
{
	struct fuse_args args = FUSE_ARGS_INIT(argc, argv);
	int rc = fuse_opt_parse(&args, NULL, no_opts, NULL);

	fuse_opt_free_args(&args);
	return rc;
}

static int parse_cmdline(int argc, char **argv)
{
	struct fuse_args args = FUSE_ARGS_INIT(argc, argv);
	struct fuse_cmdline_opts opts;
	int rc = fuse_parse_cmdline(&args, &opts);

	if (rc == 0)
		free(opts.mountpoint);
	fuse_opt_free_args(&args);
	return rc;
}

static int run_edge(void)
{
	static const char *const cases[][3] = {
		{ "-o", "=", NULL }, { "-o", "subtype=", NULL },
		{ "-o", "fsname=", NULL }, { "-o", ",,,", NULL },
		{ "-o", "", NULL }, { "-o", NULL, NULL },
		{ "-o", "\\", NULL }, { "-o", "a\\", NULL },
		{ "-o", "\\0", NULL }, { "-o", "\\000", NULL },
		{ "-o", "\\377", NULL }, { "-o", "\\400", NULL },
		{ "-o", "max_threads=", NULL },
		{ "-o", "max_threads=-1", NULL },
		{ "-o", "max_idle_threads=99999999999999999999", NULL },
		{ "-o", "max_threads=4294967296", NULL },
		{ "-o", "max_threads=1x", NULL },
		{ "-o", "max_threads", NULL },
		{ "-o", "debug=", NULL }, { "-o", "-d", NULL },
		{ "-o", "--", NULL }, { "--", "-o", NULL },
		{ "-oa\\,b", "--", NULL },
		{ "-", NULL, NULL }, { "-o=", NULL, NULL },
	};
	int bad = 0;

	for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
		char *argv[6];
		int argc = 0, rc;

		argv[argc++] = "prog";
		for (int j = 0; j < 3 && cases[i][j]; j++)
			argv[argc++] = (char *)cases[i][j];
		argv[argc++] = "/tmp";
		argv[argc] = NULL;
		rc = parse_cmdline(argc, argv);
		printf("edge %zu [%s %s] rc=%d\n", i, cases[i][0],
		       cases[i][1] ? cases[i][1] : "", rc);
		rc = parse_plain(argc, argv);
		printf("edge-plain %zu rc=%d\n", i, rc);
	}
	return bad;
}

int main(int argc, char **argv)
{
	const char *mode;
	long n;
	double t0, t1;
	int rc = 0;

	if (argc < 3) {
		fprintf(stderr, "usage: %s mode n\n", argv[0]);
		return 2;
	}
	mode = argv[1];
	n = atol(argv[2]);

	t0 = now();
	if (!strcmp(mode, "group") || !strcmp(mode, "cmdline")) {
		char *g = repeat("a", ",", n);
		char *av[] = { "prog", "-o", g, "/tmp", NULL };

		rc = !strcmp(mode, "group") ? parse_plain(3, av) :
					      parse_cmdline(4, av);
		free(g);
	} else if (!strcmp(mode, "multi") || !strcmp(mode, "cmdmulti")) {
		char **av = calloc(n + 3, sizeof(char *));

		av[0] = "prog";
		for (long i = 0; i < n; i++)
			av[i + 1] = "-oa";
		av[n + 1] = "/tmp";
		rc = !strcmp(mode, "multi") ? parse_plain(n + 1, av) :
					      parse_cmdline(n + 2, av);
		free(av);
	} else if (!strcmp(mode, "big") || !strcmp(mode, "esc") ||
		   !strcmp(mode, "octal") || !strcmp(mode, "commas")) {
		char *g = !strcmp(mode, "big") ? repeat("a", "", n) :
			  !strcmp(mode, "esc") ? repeat("a\\,", "", n) :
			  !strcmp(mode, "octal") ? repeat("\\101", "", n) :
						   repeat(",", "", n);
		char *av[] = { "prog", "-o", g, NULL };

		rc = parse_plain(3, av);
		free(g);
	} else if (!strcmp(mode, "addarg")) {
		struct fuse_args args = FUSE_ARGS_INIT(0, NULL);

		for (long i = 0; i < n && rc == 0; i++)
			rc = fuse_opt_add_arg(&args, "a");
		fuse_opt_free_args(&args);
	} else if (!strcmp(mode, "addopt") || !strcmp(mode, "addesc")) {
		char *opts = NULL;
		int esc = !strcmp(mode, "addesc");

		for (long i = 0; i < n && rc == 0; i++)
			rc = esc ? fuse_opt_add_opt_escaped(&opts, "a,b\\c") :
				   fuse_opt_add_opt(&opts, "a");
		free(opts);
	} else if (!strcmp(mode, "edge")) {
		rc = run_edge();
	} else {
		fprintf(stderr, "unknown mode %s\n", mode);
		return 2;
	}
	t1 = now();
	printf("%s %ld %.3f %ld %d\n", mode, n, t1 - t0, maxrss(), rc);
	return 0;
}
