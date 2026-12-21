/*
 * Feed hand-built requests to a libfuse low-level session and let ASan
 * report what the request parser reads.  The session is bound to one end of
 * a SOCK_SEQPACKET socketpair through the "/dev/fd/N" mountpoint, so no
 * kernel mount is involved; this process plays the kernel on the other end.
 *
 * Every request goes through fuse_session_process_buf() in a buffer that is
 * exactly as long as the request ("direct" cases), or through the normal
 * fuse_session_loop() receive buffer ("loop" cases).
 *
 * usage: libfuse-audit-ll-req CASE [N]
 */
#define FUSE_USE_VERSION FUSE_MAKE_VERSION(3, 19)
#define _GNU_SOURCE
#include <fuse_lowlevel.h>
#include <fuse_kernel.h>
#include <errno.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <time.h>
#include <unistd.h>

static struct fuse_session *se;
static int kfd; /* "kernel" end */
static volatile unsigned long sink;
static uint64_t next_unique = 100;

static void touch(const void *p, size_t n)
{
	const unsigned char *c = p;
	unsigned long s = 0;

	for (size_t i = 0; i < n; i++)
		s += c[i];
	sink += s;
}

static void t_getattr(fuse_req_t req, fuse_ino_t ino, struct fuse_file_info *fi)
{
	(void)ino; (void)fi;
	fuse_reply_err(req, ENOENT);
}

static void t_lookup(fuse_req_t req, fuse_ino_t parent, const char *name)
{
	(void)parent; (void)name;
	fuse_reply_err(req, ENOENT);
}

static void t_forget(fuse_req_t req, fuse_ino_t ino, uint64_t nlookup)
{
	(void)ino; (void)nlookup;
	fuse_reply_none(req);
}

static void t_symlink(fuse_req_t req, const char *link, fuse_ino_t parent,
		      const char *name)
{
	(void)link; (void)parent; (void)name;
	fuse_reply_err(req, EPERM);
}

/* A file system that copies what libfuse says the request carries. */
static void t_write(fuse_req_t req, fuse_ino_t ino, const char *buf,
		    size_t size, off_t off, struct fuse_file_info *fi)
{
	(void)ino; (void)off; (void)fi;
	touch(buf, size);
	fuse_reply_write(req, size);
}

static void t_setxattr(fuse_req_t req, fuse_ino_t ino, const char *name,
		       const char *value, size_t size, int flags)
{
	(void)ino; (void)name; (void)flags;
	touch(value, size);
	fuse_reply_err(req, 0);
}

static void t_ioctl(fuse_req_t req, fuse_ino_t ino, unsigned int cmd,
		    void *arg, struct fuse_file_info *fi, unsigned flags,
		    const void *in_buf, size_t in_bufsz, size_t out_bufsz)
{
	(void)ino; (void)cmd; (void)arg; (void)fi; (void)flags; (void)out_bufsz;
	touch(in_buf, in_bufsz);
	fuse_reply_ioctl(req, 0, NULL, 0);
}

static void t_retrieve_reply(fuse_req_t req, void *cookie, fuse_ino_t ino,
			     off_t offset, struct fuse_bufvec *bufv)
{
	(void)cookie; (void)ino; (void)offset;
	touch(bufv->buf[0].mem, bufv->buf[0].size);
	fuse_reply_none(req);
}

static const struct fuse_lowlevel_ops ops = {
	.getattr = t_getattr,
	.lookup = t_lookup,
	.forget = t_forget,
	.symlink = t_symlink,
	.write = t_write,
	.setxattr = t_setxattr,
	.ioctl = t_ioctl,
	.retrieve_reply = t_retrieve_reply,
};

static void drain(void)
{
	char b[65536];

	while (recv(kfd, b, sizeof(b), MSG_DONTWAIT) > 0)
		;
}

/* Build header + body into a buffer of exactly 'len' bytes. */
static void *msg(uint32_t opcode, uint64_t unique, uint64_t nodeid,
		 const void *body, size_t bodylen, uint32_t len)
{
	size_t total = sizeof(struct fuse_in_header) + bodylen;
	char *p;
	struct fuse_in_header h = {
		.len = len, .opcode = opcode, .unique = unique,
		.nodeid = nodeid, .uid = getuid(), .gid = getgid(),
		.pid = getpid(),
	};

	if (total < len)
		total = len;
	p = calloc(1, total);
	memcpy(p, &h, sizeof(h));
	if (bodylen)
		memcpy(p + sizeof(h), body, bodylen);
	return p;
}

/* Hand 'size' bytes of p to the session in an exactly sized heap buffer. */
static void direct(const void *p, size_t size)
{
	void *m = malloc(size);
	struct fuse_buf b = { .size = size, .mem = m };

	memcpy(m, p, size);
	fuse_session_process_buf(se, &b);
	free(m);
	drain();
}

static void send_req(uint32_t opcode, uint64_t nodeid, const void *body,
		     size_t bodylen)
{
	uint32_t len = sizeof(struct fuse_in_header) + bodylen;
	void *p = msg(opcode, next_unique++, nodeid, body, bodylen, len);

	direct(p, len);
	free(p);
}

static void init_body(struct fuse_init_in *in)
{
	memset(in, 0, sizeof(*in));
	in->major = FUSE_KERNEL_VERSION;
	in->minor = FUSE_KERNEL_MINOR_VERSION;
	in->max_readahead = 65536;
}

static void do_init_direct(void)
{
	struct fuse_init_in in;

	init_body(&in);
	send_req(FUSE_INIT, 0, &in, sizeof(in));
}

static void *loop_thread(void *arg)
{
	(void)arg;
	fprintf(stderr, "loop: fuse_session_loop returned %d\n",
		fuse_session_loop(se));
	return NULL;
}

static void ksend(const void *p, size_t len)
{
	if (send(kfd, p, len, 0) != (ssize_t)len) {
		perror("send");
		exit(2);
	}
}

static double now(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec / 1e9;
}

int main(int argc, char **argv)
{
	char *fargv[] = { argv[0], NULL };
	struct fuse_args args = FUSE_ARGS_INIT(1, fargv);
	const char *c = argc > 1 ? argv[1] : "ok";
	long n = argc > 2 ? atol(argv[2]) : 0;
	char mnt[32];
	int sv[2];

	if (socketpair(AF_UNIX, SOCK_SEQPACKET, 0, sv) == -1) {
		perror("socketpair");
		return 2;
	}
	kfd = sv[0];
	se = fuse_session_new(&args, &ops, sizeof(ops), NULL);
	if (!se)
		return 2;
	snprintf(mnt, sizeof(mnt), "/dev/fd/%d", sv[1]);
	if (fuse_session_mount(se, mnt) != 0)
		return 2;

	fprintf(stderr, "case %s n=%ld\n", c, n);

	if (!strcmp(c, "forget-loop")) {
		/* BATCH_FORGET through the normal receive buffer. */
		pthread_t t;
		struct fuse_init_in in;
		struct {
			struct fuse_batch_forget_in a;
			struct fuse_forget_one one;
		} bf = { { .count = n ? n : 1 << 20 }, { .nodeid = 2, .nlookup = 1 } };
		void *p;
		char r[4096];

		init_body(&in);
		p = msg(FUSE_INIT, 1, 0, &in, sizeof(in),
			sizeof(struct fuse_in_header) + sizeof(in));
		pthread_create(&t, NULL, loop_thread, NULL);
		ksend(p, sizeof(struct fuse_in_header) + sizeof(in));
		free(p);
		if (recv(kfd, r, sizeof(r), 0) <= 0) {
			perror("recv INIT reply");
			return 2;
		}
		p = msg(FUSE_BATCH_FORGET, 0, 0, &bf, sizeof(bf),
			sizeof(struct fuse_in_header) + sizeof(bf));
		ksend(p, sizeof(struct fuse_in_header) + sizeof(bf));
		free(p);
		sleep(2);
		shutdown(kfd, SHUT_RDWR);
		pthread_join(t, NULL);
		goto out;
	}

	do_init_direct();

	if (!strcmp(c, "ok")) {
		struct fuse_getattr_in g = { 0 };

		send_req(FUSE_GETATTR, 1, &g, sizeof(g));
	} else if (!strcmp(c, "hdr-short")) {
		/* 8 bytes: len + opcode only, len says 8 */
		uint32_t h[2] = { 8, FUSE_GETATTR };

		direct(h, sizeof(h));
	} else if (!strcmp(c, "getattr-short")) {
		send_req(FUSE_GETATTR, 1, NULL, 0);
	} else if (!strcmp(c, "symlink-nonul")) {
		send_req(FUSE_SYMLINK, 1, "abc", 3);
	} else if (!strcmp(c, "forget-direct")) {
		struct {
			struct fuse_batch_forget_in a;
			struct fuse_forget_one one;
		} bf = { { .count = 2 }, { .nodeid = 2, .nlookup = 1 } };

		send_req(FUSE_BATCH_FORGET, 0, &bf, sizeof(bf));
	} else if (!strcmp(c, "write-size")) {
		struct {
			struct fuse_write_in w;
			char data[16];
		} wr = { { .fh = 1, .size = n ? n : 1 << 20 }, "0123456789abcdef" };

		send_req(FUSE_WRITE, 1, &wr, sizeof(wr));
	} else if (!strcmp(c, "setxattr-size")) {
		/* FUSE_SETXATTR_EXT not negotiated: 8-byte compat header */
		struct {
			uint32_t size, flags;
			char name[8];
			char value[4];
		} sx = { n ? n : 65536, 0, "user.x", "abcd" };

		send_req(FUSE_SETXATTR, 1, &sx, sizeof(sx));
	} else if (!strcmp(c, "ioctl-insize")) {
		struct {
			struct fuse_ioctl_in io;
			char data[8];
		} ic = { { .fh = 1, .cmd = 0x1234, .in_size = n ? n : 65536,
			   .out_size = 0 }, "abcdefgh" };

		send_req(FUSE_IOCTL, 1, &ic, sizeof(ic));
	} else if (!strcmp(c, "notify-unmatched")) {
		struct fuse_notify_retrieve_in ri = { .size = 0 };

		send_req(FUSE_NOTIFY_REPLY, 1, &ri, sizeof(ri));
	} else if (!strcmp(c, "retrieve-short")) {
		/* a real pending retrieve, answered with an 8-byte body */
		uint64_t u = 0;
		char r[256];
		ssize_t k;
		void *p;

		if (fuse_lowlevel_notify_retrieve(se, 1, 4096, 0, NULL) != 0) {
			fprintf(stderr, "notify_retrieve failed\n");
			return 2;
		}
		k = recv(kfd, r, sizeof(r), 0);
		if (k >= (ssize_t)(sizeof(struct fuse_out_header) + 8))
			memcpy(&u, r + sizeof(struct fuse_out_header), 8);
		fprintf(stderr, "retrieve notify_unique=%llu\n",
			(unsigned long long)u);
		p = msg(FUSE_NOTIFY_REPLY, u, 1, &u, 8,
			sizeof(struct fuse_in_header) + 8);
		direct(p, sizeof(struct fuse_in_header) + 8);
		free(p);
	} else if (!strcmp(c, "interrupt-flood")) {
		/* n INTERRUPTs for requests that never arrive */
		struct fuse_interrupt_in ii;
		double t0 = now();

		for (long i = 0; i < n; i++) {
			ii.unique = 1000000000ULL + i;
			send_req(FUSE_INTERRUPT, 0, &ii, sizeof(ii));
		}
		printf("interrupt-flood n=%ld seconds=%.3f\n", n, now() - t0);
	} else {
		fprintf(stderr, "unknown case %s\n", c);
		return 2;
	}
out:
	/* no fuse_session_unmount(): there is no mount to take down */
	fuse_session_destroy(se);
	printf("case %s finished without a sanitizer report\n", c);
	return 0;
}
