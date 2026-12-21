/* libFuzzer target: AUSOURCE_FILE / AUSOURCE_DESCRIPTOR / AUSOURCE_FILE_POINTER.
 *
 * The input is written to a temporary file and read back through the stdio
 * based line reader.
 */
#include <stdint.h>
#include <stddef.h>
#include <stdio.h>
#include <unistd.h>
#include <fcntl.h>
#include "walk.h"

static char path[64];

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	auparse_state_t *au = NULL;
	uint64_t h = input_hash(data, size);
	unsigned int n = 0;
	FILE *f;
	int fd;

	if (path[0] == 0)
		snprintf(path, sizeof(path), "/dev/shm/au-fuzz-file.%d",
			 (int)getpid());
	f = fopen(path, "w");
	if (f == NULL)
		return 0;
	if (size)
		fwrite(data, 1, size, f);
	fclose(f);

	switch (h % 3) {
	case 0:
		au = auparse_init(AUSOURCE_FILE, path);
		break;
	case 1:
		fd = open(path, O_RDONLY);
		if (fd >= 0) {
			au = auparse_init(AUSOURCE_DESCRIPTOR,
					  (const void *)(long)fd);
			if (au == NULL)
				close(fd);
		}
		break;
	default:
		f = fopen(path, "r");
		if (f) {
			au = auparse_init(AUSOURCE_FILE_POINTER, f);
			if (au == NULL)
				fclose(f);
		}
		break;
	}
	if (au == NULL)
		return 0;
	auparse_set_escape_mode(au, (auparse_esc_t)((h >> 8) % 4));
	while (auparse_next_event(au) > 0 && n++ < 100000)
		walk_event(au, h ^ n);
	auparse_destroy(au);
	return 0;
}
