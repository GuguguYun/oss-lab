/* libFuzzer target: ausearch expressions (auparse/expression.c).
 *
 * Input layout: <expression> NUL <log text>.  Without a NUL the first line is
 * the expression and the rest is the log; an empty log is replaced by a small
 * built-in one so that every parsed expression is also evaluated.
 */
#include <stdint.h>
#include <stddef.h>
#include "walk.h"

static const char builtin_log[] =
"type=SYSCALL msg=audit(1143146623.875:143): arch=c000003e syscall=188 success=yes exit=0 a0=7fffffa9a9f0 a1=3958d11333 a2=5131f0 a3=20 items=1 ppid=1 pid=2027 auid=848 uid=0 gid=0 euid=0 suid=0 fsuid=0 egid=0 sgid=0 fsgid=0 tty=tty3 ses=1 comm=\"login\" exe=\"/bin/login\" subj=system_u:system_r:local_login_t:s0-s0:c0.c255 key=\"k1\"\n"
"type=CWD msg=audit(1143146623.875:143): cwd=\"/root\"\n"
"type=PATH msg=audit(1143146623.875:143): item=0 name=\"../etc/passwd\" inode=1 dev=08:01 mode=0100644 ouid=0 ogid=0 rdev=00:00 nametype=NORMAL\n"
"type=PROCTITLE msg=audit(1143146623.875:143): proctitle=6C6F67696E002D2D\n"
"type=EOE msg=audit(1143146623.875:143): \n"
"type=USER_LOGIN msg=audit(1143146623.879:146): pid=2027 uid=0 auid=848 ses=1 msg='op=login acct=\"root\" exe=\"/bin/login\" hostname=? addr=? terminal=tty3 res=success'\n"
"node=host2 type=AVC msg=audit(1143146624.000:147): avc:  denied  { read } for  pid=1 comm=\"x\" name=\"y\" scontext=a:b:c:s0 tcontext=d:e:f:s0 tclass=file permissive=0\n"
"type=SOCKADDR msg=audit(1143146624.100:148): saddr=0200005000000000\n";

int LLVMFuzzerTestOneInput(const uint8_t *data, size_t size)
{
	auparse_state_t *au;
	uint64_t h = input_hash(data, size);
	char *copy, *expr, *log, *err = NULL;
	unsigned int n = 0;
	int rc;

	copy = malloc(size + 1);
	if (copy == NULL)
		return 0;
	memcpy(copy, data, size);
	copy[size] = 0;
	expr = copy;
	log = memchr(copy, 0, size);
	if (log == NULL)
		log = strchr(copy, '\n');
	if (log)
		*log++ = 0;
	if (log == NULL || *log == 0)
		log = (char *)builtin_log;

	au = auparse_init(AUSOURCE_BUFFER, log);
	if (au == NULL) {
		free(copy);
		return 0;
	}
	rc = ausearch_add_expression(au, expr, &err,
				     (ausearch_rule_t)(h % 3));
	free(err);
	err = NULL;
	if (h & 8) {
		/* A second, fixed expression combined with OR or AND. */
		if (ausearch_add_expression(au, "\\timestamp >= ts:0.0", &err,
				(h & 16) ? AUSEARCH_RULE_OR :
					   AUSEARCH_RULE_AND) != 0)
			free(err);
	}
	if (rc == 0) {
		ausearch_set_stop(au, (austop_t)((h >> 8) % 3));
		while (ausearch_next_event(au) > 0 && n++ < 100000) {
			au_fuzz_sink += ausearch_cur_event(au);
			touch(auparse_get_field_str(au));
			touch(auparse_interpret_field(au));
			if (auparse_next_event(au) <= 0)
				break;
		}
	}
	auparse_destroy(au);
	free(copy);
	return 0;
}
