/*
 * Read a log file with libauparse (AUSOURCE_FILE) and walk every field
 * of every record of every event, the way aulast and most auparse users
 * do.  With -i, also interpret each field.  Prints counts so that two
 * builds can be compared.
 */
#include <stdio.h>
#include <string.h>
#include <auparse.h>

int main(int argc, char **argv)
{
	unsigned long events = 0, records = 0, fields = 0, bytes = 0;
	int interp = 0;
	auparse_state_t *au;

	if (argc > 2 && strcmp(argv[1], "-i") == 0) {
		interp = 1;
		argv++;
		argc--;
	}
	if (argc != 2) {
		fprintf(stderr, "usage: auparse-walk [-i] <log>\n");
		return 2;
	}
	au = auparse_init(AUSOURCE_FILE, argv[1]);
	if (au == NULL) {
		perror("auparse_init");
		return 1;
	}
	while (auparse_next_event(au) > 0) {
		events++;
		do {
			records++;
			if (auparse_first_field(au) <= 0)
				continue;
			do {
				const char *s;

				fields++;
				s = interp ? auparse_interpret_field(au) :
					     auparse_get_field_str(au);
				if (s)
					bytes += strlen(s);
			} while (auparse_next_field(au) > 0);
		} while (auparse_next_record(au) > 0);
	}
	auparse_destroy(au);
	printf("events=%lu records=%lu fields=%lu bytes=%lu\n",
	       events, records, fields, bytes);
	return 0;
}
