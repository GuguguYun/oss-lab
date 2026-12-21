/* libFuzzer target: ausearch's own line reader, record grouping (lol),
 * field extraction (ausearch-parse.c), matching and report output.
 *
 * ausearch.c is included with main renamed so its static helpers can be
 * called.  Options come from AU_FUZZ_ARGS and are parsed once.
 */
#include <stdint.h>
#include <stddef.h>
#define main ausearch_main
#include "ausearch.c"
#undef main
#include "tool_args.h"

int LLVMFuzzerInitialize(int *argc, char ***argv)
{
	char **args;
	int n;

	au_fuzz_write("ausearch", NULL, 0);
	n = au_fuzz_argv("ausearch", "-if", &args);
	if (check_params(n, args)) {
		fprintf(stderr, "check_params failed\n");
		abort();
	}
	_set_aumessage_mode(MSG_QUIET, DBG_NO);
	lol_set_eoe_timeout(2);
	au_fuzz_quiet_stdout();
	return 0;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	au_fuzz_write("ausearch", data, size);
	found = 0;
	lol_create(&lo);
	process_file(user_file);
	lol_clear(&lo);
	return 0;
}
