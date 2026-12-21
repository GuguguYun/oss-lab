/* Build an argv for a tool from AU_FUZZ_ARGS (space separated). */
#ifndef AU_FUZZ_TOOL_ARGS_H
#define AU_FUZZ_TOOL_ARGS_H

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char au_fuzz_path[64];

static void au_fuzz_write(const char *tool, const uint8_t *data, size_t size)
{
	FILE *fp;

	if (au_fuzz_path[0] == 0)
		snprintf(au_fuzz_path, sizeof(au_fuzz_path),
			 "/dev/shm/au-fuzz-%s.%d", tool, (int)getpid());
	fp = fopen(au_fuzz_path, "w");
	if (fp == NULL)
		abort();
	if (size)
		fwrite(data, 1, size, fp);
	fclose(fp);
}

/* argv = { tool, flag, path, AU_FUZZ_ARGS words..., NULL } */
static int au_fuzz_argv(const char *tool, const char *flag, char ***out)
{
	const char *env = getenv("AU_FUZZ_ARGS");
	char *copy = strdup(env ? env : ""), *tok, *save = NULL;
	char **argv = calloc(64, sizeof(char *));
	int n = 0;

	argv[n++] = (char *)tool;
	argv[n++] = (char *)flag;
	argv[n++] = au_fuzz_path;
	for (tok = strtok_r(copy, " ", &save); tok && n < 62;
	     tok = strtok_r(NULL, " ", &save))
		argv[n++] = tok;
	argv[n] = NULL;
	*out = argv;
	return n;
}

static void au_fuzz_quiet_stdout(void)
{
	if (getenv("AU_FUZZ_STDOUT") == NULL &&
	    freopen("/dev/null", "w", stdout) == NULL)
		abort();
}

#endif
