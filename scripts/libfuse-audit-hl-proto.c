/*
 * Drive lib/fuse.c (the high-level library) with hand-made FUSE requests
 * over a socket pair, without a mount and without custom io: fuse_mount()
 * on "/dev/fd/N" adopts the socket, and fuse_session_process_buf() runs
 * each request synchronously in this thread (the same trick as the test
 * in upstream PR #1666).
 *
 *   proto dotdot              LOOKUP "." then ".." on the root (#1694)
 *   proto dotdot-unlinked     LOOKUP ".." on a directory after RMDIR
 *   proto rename-self         RENAME(dir, "f", dir, "f") (#1686)
 *   proto link-self           LINK(node of "f", dir, "f")
 *   proto thrash PEAK ITERS   node tables: grow to PEAK nodes, forget down
 *                             to around PEAK/2, then time LOOKUP+FORGET of
 *                             one extra name at each count
 *   proto readdir N SIZE OFFS list a directory of N entries with READDIR
 *                             requests of SIZE bytes; OFFS=1 offset mode
 *   proto deep DEPTH ITERS    GETATTR on a node DEPTH directories down
 *
 * A request that does not come back within HANG_SECS prints "HANG" and
 * exits 2.
 */
#define FUSE_USE_VERSION FUSE_MAKE_VERSION(3, 19)

#include <fuse.h>
#include <fuse_lowlevel.h>
#include <fuse_kernel.h>

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define HANG_SECS 5

static struct fuse_session *se;
static int peer_fd;
static uint64_t unique;
static unsigned char reply[1 << 20];
static const char *hang_what = "";

static unsigned long n_big;
static int offsets;

static int t_getattr(const char *path, struct stat *st,
		     struct fuse_file_info *fi)
{
	const char *last = strrchr(path, '/') + 1;

	(void)fi;
	memset(st, 0, sizeof(*st));
	if (strcmp(path, "/") == 0 || last[0] == 'd' ||
	    strcmp(path, "/big") == 0) {
		st->st_mode = S_IFDIR | 0755;
		st->st_nlink = 2;
	} else {
		st->st_mode = S_IFREG | 0644;
		st->st_nlink = 1;
	}
	return 0;
}

static int t_readdir(const char *path, void *buf, fuse_fill_dir_t filler,
		     off_t off, struct fuse_file_info *fi,
		     enum fuse_readdir_flags flags)
{
	struct stat st;
	char name[16];
	unsigned long i;

	(void)path;
	(void)fi;
	(void)flags;
	t_getattr("/f", &st, NULL);
	for (i = offsets ? off : 0; i < n_big; i++) {
		snprintf(name, sizeof(name), "f%08lu", i);
		if (filler(buf, name, &st, offsets ? i + 1 : 0, 0))
			break;
	}
	return 0;
}

static int t_ok2(const char *a, const char *b, unsigned int flags)
{
	(void)a; (void)b; (void)flags;
	return 0;
}

static int t_link(const char *a, const char *b)
{
	(void)a; (void)b;
	return 0;
}

static int t_rmdir(const char *a)
{
	(void)a;
	return 0;
}

static const struct fuse_operations t_ops = {
	.getattr = t_getattr,
	.readdir = t_readdir,
	.rename  = t_ok2,
	.link    = t_link,
	.rmdir   = t_rmdir,
};

static void on_alarm(int sig)
{
	char msg[128];
	int n = snprintf(msg, sizeof(msg),
			 "HANG: %s did not return in %d s\n", hang_what,
			 HANG_SECS);
	(void)sig;
	if (write(1, msg, n) < 0) {}
	_exit(2);
}

/*
 * Send one request. Returns the reply error (0 or -errno), or 1 for
 * FORGET, which has no reply. *body/*len get the payload.
 */
static int request(uint32_t opcode, uint64_t nodeid, const void *arg,
		   size_t size, void **body, size_t *len)
{
	static unsigned char in[8192];
	struct fuse_in_header *h = (struct fuse_in_header *)in;
	struct fuse_out_header *out = (struct fuse_out_header *)reply;
	struct fuse_buf buf;
	ssize_t res;

	if (size > sizeof(in) - sizeof(*h)) {
		fprintf(stderr, "opcode %u: body too big\n", opcode);
		exit(1);
	}
	memset(in, 0, sizeof(*h));
	h->len = sizeof(*h) + size;
	h->opcode = opcode;
	h->unique = ++unique;
	h->nodeid = nodeid;
	h->uid = getuid();
	h->gid = getgid();
	h->pid = getpid();
	memcpy(in + sizeof(*h), arg, size);
	buf = (struct fuse_buf){ .size = h->len, .mem = in };
	alarm(HANG_SECS);
	fuse_session_process_buf(se, &buf);
	alarm(0);
	if (opcode == FUSE_FORGET)
		return 1;

	res = recv(peer_fd, reply, sizeof(reply), MSG_DONTWAIT);
	if (res < (ssize_t)sizeof(*out) || out->len != (uint32_t)res) {
		fprintf(stderr, "opcode %u: reply missing or incomplete (%zd)\n",
			opcode, res);
		exit(1);
	}
	if (body)
		*body = reply + sizeof(*out);
	if (len)
		*len = res - sizeof(*out);
	return out->error;
}

static uint64_t lookup(uint64_t parent, const char *name)
{
	struct fuse_entry_out *e;
	int err;

	hang_what = "LOOKUP";
	err = request(FUSE_LOOKUP, parent, name, strlen(name) + 1,
		      (void **)&e, NULL);
	if (err) {
		fprintf(stderr, "LOOKUP %s: %s\n", name, strerror(-err));
		exit(1);
	}
	return e->nodeid;
}

static void forget(uint64_t nodeid)
{
	struct fuse_forget_in fo = { .nlookup = 1 };

	request(FUSE_FORGET, nodeid, &fo, sizeof(fo), NULL, NULL);
}

static double now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

static void setup(char *argv0)
{
	char *argv[] = { argv0, NULL };
	struct fuse_args args = FUSE_ARGS_INIT(1, argv);
	struct fuse_init_in init = {
		.major = FUSE_KERNEL_VERSION,
		.minor = 31,
		.flags = FUSE_DO_READDIRPLUS | FUSE_EXPORT_SUPPORT,
	};
	char mountpoint[32];
	struct fuse *f;
	int sv[2], sz = 8 << 20;

	if (socketpair(AF_UNIX, SOCK_SEQPACKET, 0, sv) == -1) {
		perror("socketpair");
		exit(1);
	}
	setsockopt(sv[0], SOL_SOCKET, SO_SNDBUF, &sz, sizeof(sz));
	setsockopt(sv[1], SOL_SOCKET, SO_RCVBUF, &sz, sizeof(sz));
	peer_fd = sv[1];
	f = fuse_new(&args, &t_ops, sizeof(t_ops), NULL);
	if (f == NULL) {
		fprintf(stderr, "fuse_new failed\n");
		exit(1);
	}
	snprintf(mountpoint, sizeof(mountpoint), "/dev/fd/%d", sv[0]);
	if (fuse_mount(f, mountpoint) != 0) {
		fprintf(stderr, "fuse_mount(%s) failed\n", mountpoint);
		exit(1);
	}
	se = fuse_get_session(f);
	signal(SIGALRM, on_alarm);
	hang_what = "INIT";
	request(FUSE_INIT, 0, &init, sizeof(init), NULL, NULL);
}

static int t_dotdot(int unlinked)
{
	struct fuse_entry_out *e;
	uint64_t dir = FUSE_ROOT_ID;
	int err;

	if (unlinked) {
		dir = lookup(FUSE_ROOT_ID, "dgone");
		hang_what = "RMDIR";
		err = request(FUSE_RMDIR, FUSE_ROOT_ID, "dgone",
			      sizeof("dgone"), NULL, NULL);
		printf("RMDIR dgone (node %llu): %d\n",
		       (unsigned long long)dir, err);
	}
	hang_what = "LOOKUP .";
	err = request(FUSE_LOOKUP, dir, ".", 2, (void **)&e, NULL);
	printf("LOOKUP(%llu, \".\"): %d %s\n", (unsigned long long)dir, err,
	       err ? strerror(-err) : "");
	fflush(stdout);
	hang_what = "LOOKUP ..";
	err = request(FUSE_LOOKUP, dir, "..", 3, (void **)&e, NULL);
	printf("LOOKUP(%llu, \"..\"): %d %s -> node %llu\n",
	       (unsigned long long)dir, err, err ? strerror(-err) : "",
	       err ? 0ULL : (unsigned long long)e->nodeid);
	return 0;
}

static int t_rename_self(void)
{
	unsigned char arg[64];
	struct fuse_rename_in *ri = (struct fuse_rename_in *)arg;
	uint64_t dir = lookup(FUSE_ROOT_ID, "dsub");
	size_t len = sizeof(*ri);
	int err;

	lookup(dir, "f");
	memset(arg, 0, sizeof(arg));
	ri->newdir = dir;
	memcpy(arg + len, "f", 2);
	len += 2;
	memcpy(arg + len, "f", 2);
	len += 2;
	printf("RENAME(%llu, \"f\" -> %llu, \"f\") ...\n",
	       (unsigned long long)dir, (unsigned long long)dir);
	fflush(stdout);
	hang_what = "RENAME(f, f)";
	err = request(FUSE_RENAME, dir, arg, len, NULL, NULL);
	printf("RENAME returned %d\n", err);
	return 0;
}

static int t_link_self(void)
{
	unsigned char arg[64];
	struct fuse_link_in *li = (struct fuse_link_in *)arg;
	uint64_t dir = lookup(FUSE_ROOT_ID, "dsub");
	uint64_t f = lookup(dir, "f");
	size_t len = sizeof(*li);
	int err;

	memset(arg, 0, sizeof(arg));
	li->oldnodeid = f;
	memcpy(arg + len, "f", 2);
	len += 2;
	printf("LINK(node %llu -> %llu, \"f\") ...\n",
	       (unsigned long long)f, (unsigned long long)dir);
	fflush(stdout);
	hang_what = "LINK(f -> f)";
	err = request(FUSE_LINK, dir, arg, len, NULL, NULL);
	printf("LINK returned %d\n", err);
	return 0;
}

static int t_thrash(unsigned long peak, unsigned long iters)
{
	uint64_t *ids = calloc(peak + 1, sizeof(*ids));
	unsigned long i, have, target, lo, hi;
	char name[32];
	double t0, t;

	t0 = now();
	for (i = 0; i < peak; i++) {
		snprintf(name, sizeof(name), "n%lu", i);
		ids[i] = lookup(FUSE_ROOT_ID, name);
	}
	printf("grow: %lu LOOKUPs in %.2f s\n", peak, now() - t0);
	have = peak;
	/* the root holds one more id-table entry than name-table entries */
	lo = peak / 2 - 6;
	hi = peak / 2 + 3;
	printf("| file nodes | us per LOOKUP+FORGET |\n|---|---|\n");
	/* a far-away count first, as the baseline */
	for (target = peak / 2 + 1000; ; target--) {
		while (have > target)
			forget(ids[--have]);
		t0 = now();
		for (i = 0; i < iters; i++)
			forget(lookup(FUSE_ROOT_ID, "extra"));
		t = now() - t0;
		printf("| %lu | %.1f |\n", target, t / iters * 1e6);
		fflush(stdout);
		if (target == peak / 2 + 1000)
			target = hi + 1;
		if (target == lo)
			break;
	}
	free(ids);
	return 0;
}

static int t_readdir_scale(unsigned long n, unsigned size, int offs)
{
	struct fuse_open_in op = { .flags = O_RDONLY | O_DIRECTORY };
	struct fuse_open_out *opened;
	struct fuse_read_in rd;
	struct fuse_release_in rel;
	uint64_t dir, fh, seen = 0, reqs = 0;
	double t0, t;
	size_t len;
	void *body;
	int err;

	n_big = n;
	offsets = offs;
	dir = lookup(FUSE_ROOT_ID, "big");
	hang_what = "OPENDIR";
	err = request(FUSE_OPENDIR, dir, &op, sizeof(op), (void **)&opened,
		      NULL);
	if (err)
		return 1;
	fh = opened->fh;
	memset(&rd, 0, sizeof(rd));
	rd.fh = fh;
	rd.size = size;
	hang_what = "READDIR";
	t0 = now();
	for (;;) {
		struct fuse_dirent *d;
		size_t p = 0;

		err = request(FUSE_READDIR, dir, &rd, sizeof(rd), &body, &len);
		reqs++;
		if (err || len == 0)
			break;
		while (p < len) {
			d = (struct fuse_dirent *)((char *)body + p);
			rd.offset = d->off;
			seen++;
			p += FUSE_DIRENT_SIZE(d);
		}
	}
	t = now() - t0;
	memset(&rel, 0, sizeof(rel));
	rel.fh = fh;
	request(FUSE_RELEASEDIR, dir, &rel, sizeof(rel), NULL, NULL);
	printf("| %s | %lu | %u | %llu | %llu | %.3f |\n",
	       offs ? "offsets" : "off=0 (list)", n, size,
	       (unsigned long long)seen, (unsigned long long)reqs, t);
	return seen != n;
}

static int t_deep(unsigned long depth, unsigned long iters)
{
	struct fuse_getattr_in ga = { 0 };
	uint64_t node = FUSE_ROOT_ID;
	unsigned long d, i;
	double t0, t;

	t0 = now();
	for (d = 0; d < depth; d++)
		node = lookup(node, "d");
	t = now() - t0;
	hang_what = "GETATTR";
	t0 = now();
	for (i = 0; i < iters; i++)
		request(FUSE_GETATTR, node, &ga, sizeof(ga), NULL, NULL);
	printf("| %lu | %.3f | %.2f |\n", depth, t,
	       (now() - t0) / iters * 1e6);
	return 0;
}

int main(int argc, char *argv[])
{
	const char *t = argc > 1 ? argv[1] : "";
	unsigned long a = argc > 2 ? strtoul(argv[2], NULL, 0) : 0;
	unsigned long b = argc > 3 ? strtoul(argv[3], NULL, 0) : 0;
	unsigned long c = argc > 4 ? strtoul(argv[4], NULL, 0) : 0;

	setvbuf(stdout, NULL, _IOLBF, 0);
	setup(argv[0]);
	if (!strcmp(t, "dotdot"))
		return t_dotdot(0);
	if (!strcmp(t, "dotdot-unlinked"))
		return t_dotdot(1);
	if (!strcmp(t, "rename-self"))
		return t_rename_self();
	if (!strcmp(t, "link-self"))
		return t_link_self();
	if (!strcmp(t, "thrash"))
		return t_thrash(a, b);
	if (!strcmp(t, "readdir"))
		return t_readdir_scale(a, b, c);
	if (!strcmp(t, "deep"))
		return t_deep(a, b);
	fprintf(stderr, "unknown test %s\n", t);
	return 1;
}
