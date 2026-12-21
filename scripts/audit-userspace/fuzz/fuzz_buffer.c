/* libFuzzer target: AUSOURCE_BUFFER / AUSOURCE_BUFFER_ARRAY, read in one go.
 *
 * NUL bytes in the input split it into the entries of a buffer array.  When
 * the input has no NUL it is parsed as one buffer, and then again through
 * auparse_new_buffer() on the same parser state.
 */
#include <stdint.h>
#include <stddef.h>
#include "walk.h"

static void walk_all(auparse_state_t *au, uint64_t h)
{
	unsigned int n = 0;

	auparse_set_escape_mode(au, (auparse_esc_t)(h % 4));
	while (auparse_next_event(au) > 0 && n++ < 100000)
		walk_event(au, h ^ n);
}

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	auparse_state_t *au;
	uint64_t h = input_hash(data, size);
	char *copy = malloc(size + 1);

	if (copy == NULL)
		return 0;
	memcpy(copy, data, size);
	copy[size] = 0;

	if (memchr(data, 0, size)) {
		/* Buffer array: one entry per NUL-terminated piece. */
		size_t cnt = 1, i, j = 0;
		char **arr;

		for (i = 0; i < size; i++)
			if (copy[i] == 0)
				cnt++;
		arr = calloc(cnt + 1, sizeof(char *));
		if (arr) {
			arr[j++] = copy;
			for (i = 0; i < size; i++)
				if (copy[i] == 0)
					arr[j++] = copy + i + 1;
			au = auparse_init(AUSOURCE_BUFFER_ARRAY, arr);
			if (au) {
				walk_all(au, h);
				auparse_destroy(au);
			}
			free(arr);
		}
	} else {
		au = auparse_init(AUSOURCE_BUFFER, copy);
		if (au) {
			walk_all(au, h);
			/* Re-parse with the same state: caches, lol and
			 * interpretation lists are reused. */
			if (auparse_new_buffer(au, copy, size) == 0)
				walk_all(au, h >> 1);
			auparse_destroy(au);
		}
	}
	free(copy);
	return 0;
}
