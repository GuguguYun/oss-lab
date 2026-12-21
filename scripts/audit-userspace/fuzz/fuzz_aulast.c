/* libFuzzer target: aulast session tracking over libauparse.
 *
 * aulast.c is included with main renamed; the whole main runs per input.
 * The input hash picks --bad / --proof / --user / --tty.
 */
#include <stdint.h>
#include <stddef.h>
#define main aulast_main
#include "aulast.c"
#undef main
#include "tool_args.h"
#include "walk.h"

int LLVMFuzzerInitialize(int *argc, char ***argv)
{
	au_fuzz_quiet_stdout();
	return 0;
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	uint64_t h = input_hash(data, size);
	char *args[12];
	int n = 0;

	au_fuzz_write("aulast", data, size);
	bad = proof = debug = 0;
	user = cterm = NULL;
	kernel = NULL;
	f = NULL;
	args[n++] = "aulast";
	args[n++] = "-f";
	args[n++] = au_fuzz_path;
	if (h & 1)
		args[n++] = "--bad";
	if (h & 2)
		args[n++] = "--proof";
	if ((h & 12) == 4) {
		args[n++] = "--user";
		args[n++] = "u1";
	}
	if ((h & 48) == 16) {
		args[n++] = "--tty";
		args[n++] = "pts/0";
	}
	args[n] = NULL;
	aulast_main(n, args);
	return 0;
}
