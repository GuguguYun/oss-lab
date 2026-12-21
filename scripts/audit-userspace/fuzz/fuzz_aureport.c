/* libFuzzer target: aureport's reader, scanner and report output.
 *
 * aureport.c is included with main renamed.  Options (the report type)
 * come from AU_FUZZ_ARGS and are parsed once; each input is a fresh run.
 */
#include <stdint.h>
#include <stddef.h>
#define main aureport_main
#include "aureport.c"
#undef main
#include "tool_args.h"

int LLVMFuzzerInitialize(int *argc, char ***argv)
{
	char **args;
	int n;

	au_fuzz_write("aureport", NULL, 0);
	n = au_fuzz_argv("aureport", "-if", &args);
	if (check_params(n, args)) {
		fprintf(stderr, "check_params failed\n");
		abort();
	}
	_set_aumessage_mode(MSG_QUIET, DBG_NO);
	au_fuzz_quiet_stdout();
	au = auparse_init(AUSOURCE_BUFFER, "");
	if (au == NULL)
		abort();
	lol_set_eoe_timeout(2);
	print_title();
	return 0;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	au_fuzz_write("aureport", data, size);
	very_first_event.sec = 0;
	found = 0;
	reset_counters();
	lol_create(&lo);
	process_file(user_file);
	lol_clear(&lo);
	if (found || report_detail != D_DETAILED || report_type == RPT_TIME)
		print_wrap_up();
	destroy_counters();
	aulookup_destroy_uid_list();
	lookup_uid_destroy_list();
	return 0;
}
