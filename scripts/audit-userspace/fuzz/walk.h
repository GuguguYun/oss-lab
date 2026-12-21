/* Shared helpers for the audit-userspace libFuzzer targets.
 *
 * walk_event() touches everything a consumer of libauparse can read from the
 * current event: every record, every field (raw, typed and interpreted),
 * searches by field name, cursor jumps, and the normalizer API.
 */
#ifndef AU_FUZZ_WALK_H
#define AU_FUZZ_WALK_H

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include "auparse.h"

static volatile size_t au_fuzz_sink;

static void touch(const char *s)
{
	if (s)
		au_fuzz_sink += strlen(s);
}

/* FNV-1a over the whole input: picks chunk sizes and modes without needing
 * control bytes, so the same raw log files can seed every target. */
static uint64_t input_hash(const uint8_t *data, size_t size)
{
	uint64_t h = 1469598103934665603ULL;
	size_t i;

	for (i = 0; i < size; i++) {
		h ^= data[i];
		h *= 1099511628211ULL;
	}
	return h;
}

static void walk_fields(auparse_state_t *au)
{
	if (auparse_first_field(au) <= 0)
		return;
	do {
		touch(auparse_get_field_name(au));
		touch(auparse_get_field_str(au));
		au_fuzz_sink += auparse_get_field_type(au);
		au_fuzz_sink += auparse_get_field_int(au);
		au_fuzz_sink += auparse_get_field_num(au);
		touch(auparse_interpret_field(au));
		touch(auparse_interpret_realpath(au));
		touch(auparse_interpret_sock_family(au));
		touch(auparse_interpret_sock_port(au));
		touch(auparse_interpret_sock_address(au));
	} while (auparse_next_field(au) > 0);
}

static void touch_norm_field(auparse_state_t *au, int rc)
{
	if (rc == 1) {
		touch(auparse_get_field_name(au));
		touch(auparse_get_field_str(au));
		touch(auparse_interpret_field(au));
	}
}

static void walk_normalize(auparse_state_t *au, normalize_option_t opt)
{
	int n;

	if (auparse_normalize(au, opt) != 0)
		return;
	touch(auparse_normalize_get_event_kind(au));
	touch_norm_field(au, auparse_normalize_session(au));
	touch_norm_field(au, auparse_normalize_subject_primary(au));
	touch_norm_field(au, auparse_normalize_subject_secondary(au));
	touch(auparse_normalize_subject_kind(au));
	n = 0;
	if (auparse_normalize_subject_first_attribute(au) == 1) {
		do {
			touch_norm_field(au, 1);
		} while (++n < 4096 &&
			 auparse_normalize_subject_next_attribute(au) == 1);
	}
	touch(auparse_normalize_get_action(au));
	touch_norm_field(au, auparse_normalize_object_primary(au));
	touch_norm_field(au, auparse_normalize_object_secondary(au));
	touch_norm_field(au, auparse_normalize_object_primary2(au));
	touch(auparse_normalize_object_kind(au));
	n = 0;
	if (auparse_normalize_object_first_attribute(au) == 1) {
		do {
			touch_norm_field(au, 1);
		} while (++n < 4096 &&
			 auparse_normalize_object_next_attribute(au) == 1);
	}
	touch_norm_field(au, auparse_normalize_get_results(au));
	touch(auparse_normalize_how(au));
	touch_norm_field(au, auparse_normalize_key(au));
}

static const char *const find_names[] = {
	"type", "pid", "uid", "auid", "ses", "name", "saddr", "proctitle",
	"a0", "a1", "a2", "a3", "cwd", "exe", "comm", "msg", "key", "cmd",
	"data", "syscall", "exit", "success", "res", "addr", "hostname",
	"terminal", "acct", "nametype", "item", "items", "argc", "inode",
	"mode", "obj", "subj", "scontext", "tcontext", "tclass", "path",
	NULL
};

static void walk_event(auparse_state_t *au, uint64_t h)
{
	const au_event_t *e;
	char *node;
	unsigned int i, nrec;
	int k;

	e = auparse_get_timestamp(au);
	if (e) {
		au_fuzz_sink += e->sec + e->milli + e->serial;
		touch(e->host);
		au_fuzz_sink += auparse_timestamp_compare(e, e);
		au_fuzz_sink += auparse_node_compare(e, e);
	}
	au_fuzz_sink += auparse_get_time(au) + auparse_get_milli(au) +
			auparse_get_serial(au);
	node = (char *)auparse_get_node(au);
	free(node);

	nrec = auparse_get_num_records(au);
	if (auparse_first_record(au) > 0) {
		do {
			au_fuzz_sink += auparse_get_type(au);
			touch(auparse_get_type_name(au));
			au_fuzz_sink += auparse_get_line_number(au);
			touch(auparse_get_filename(au));
			touch(auparse_get_record_text(au));
			touch(auparse_get_record_interpretations(au));
			au_fuzz_sink += auparse_get_record_num(au);
			au_fuzz_sink += auparse_get_num_fields(au);
			walk_fields(au);
		} while (auparse_next_record(au) > 0);
	}

	/* Random access, from the last record back to the first. */
	for (i = nrec; i > 0; i--) {
		if (auparse_goto_record_num(au, i - 1) != 1)
			continue;
		unsigned int nf = auparse_get_num_fields(au);
		if (nf && auparse_goto_field_num(au, (unsigned int)(h % nf)) == 1) {
			touch(auparse_get_field_str(au));
			touch(auparse_interpret_field(au));
		}
	}

	/* Field searches across the event. */
	for (k = 0; find_names[k]; k++) {
		if ((h >> (k % 60)) & 1)
			continue;
		auparse_first_record(au);
		if (auparse_find_field(au, find_names[k])) {
			int n = 0;

			touch(auparse_interpret_field(au));
			while (++n < 4096 && auparse_find_field_next(au))
				touch(auparse_interpret_field(au));
		}
	}

	walk_normalize(au, (h & 2) ? NORM_OPT_NO_ATTRS : NORM_OPT_ALL);
}

#endif
