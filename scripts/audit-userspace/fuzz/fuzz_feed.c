/* libFuzzer target: AUSOURCE_FEED.
 *
 * The input is fed in chunks whose sizes come from a PRNG seeded with a hash
 * of the input, then flushed.  Every delivered event is walked completely,
 * including interpretation and normalization.
 */
#include <stdint.h>
#include <stddef.h>
#include "walk.h"

struct feed_ctx {
	uint64_t h;
	unsigned int events;
};

static void feed_cb(auparse_state_t *au, auparse_cb_event_t type, void *data)
{
	struct feed_ctx *ctx = data;

	if (type != AUPARSE_CB_EVENT_READY)
		return;
	ctx->events++;
	walk_event(au, ctx->h ^ ctx->events);
}

static const size_t chunk_sizes[] = {
	1, 2, 3, 5, 7, 16, 31, 64, 127, 255, 512, 1023, 4096, 8191, 65536
};

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	struct feed_ctx ctx = { 0, 0 };
	auparse_state_t *au;
	uint64_t h, rng;
	size_t off = 0;

	h = input_hash(data, size);
	ctx.h = h;
	rng = h | 1;

	au = auparse_init(AUSOURCE_FEED, NULL);
	if (au == NULL)
		return 0;
	auparse_set_escape_mode(au, (auparse_esc_t)(h % 4));
	auparse_add_callback(au, feed_cb, &ctx, NULL);

	while (off < size) {
		size_t n;

		rng ^= rng << 13;
		rng ^= rng >> 7;
		rng ^= rng << 17;
		if (h & 1)
			n = size - off;
		else
			n = chunk_sizes[rng % (sizeof(chunk_sizes) /
					       sizeof(chunk_sizes[0]))];
		if (n > size - off)
			n = size - off;
		auparse_feed(au, (const char *)data + off, n);
		off += n;
		au_fuzz_sink += auparse_feed_has_data(au);
		if ((rng >> 32) % 7 == 0)
			au_fuzz_sink += auparse_feed_has_ready_event(au);
		if ((rng >> 40) % 17 == 0)
			auparse_feed_age_events(au);
	}
	auparse_flush_feed(au);
	au_fuzz_sink += auparse_feed_has_data(au);
	auparse_destroy(au);
	return 0;
}
