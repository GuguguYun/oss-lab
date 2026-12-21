/*
 * Low-level filesystem with a 1 MiB file, a large directory and a large
 * xattr, for checking replies over fuse io-uring when max_write is not a
 * multiple of the page size.
 *
 *   MW_MAX_WRITE  conn->max_write set in init (default: library default)
 *   MW_MODE       how READ replies: buf (fuse_reply_buf), data (fuse_reply_data
 *                 from memory) or fd (fuse_reply_data from a memfd)
 *   MW_NENT       directory entries (default 3000)
 *   MW_XATTR      size of user.big (default 6000)
 *
 * "mw --dump FILE" writes the expected content of /big to FILE.
 * At exit it prints how many READ / READDIR requests asked for more than
 * max_write, and how many replies failed.
 */
#define FUSE_USE_VERSION FUSE_MAKE_VERSION(3, 19)
#define _GNU_SOURCE

#include <fuse_lowlevel.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <stdatomic.h>
#include <sys/mman.h>

#define BIG_SIZE (1024 * 1024)
#define INO_BIG 2
#define INO_DIR 3
#define INO_ENT0 100

static unsigned char *big;
static int big_fd = -1;
static unsigned int max_write;
static const char *mode = "buf";
static unsigned int nent = 3000;
static size_t xattr_size = 6000;

static atomic_uint reads, reads_over, readdirs, readdirs_over, reply_fail;
static atomic_uint max_read_req, max_readdir_req;

static void fill_big(unsigned char *p)
{
	for (size_t i = 0; i < BIG_SIZE; i++)
		p[i] = (unsigned char)((i * 2654435761u) >> 13);
}

static void note_max(atomic_uint *m, unsigned int v)
{
	unsigned int cur = atomic_load(m);

	while (v > cur && !atomic_compare_exchange_weak(m, &cur, v))
		;
}

static void ent_name(char *buf, size_t sz, unsigned int i)
{
	snprintf(buf, sz, "entry-%08u-padding-padding-padding-padding", i);
}

static int mw_stat(fuse_ino_t ino, struct stat *st)
{
	memset(st, 0, sizeof(*st));
	st->st_ino = ino;
	if (ino == 1 || ino == INO_DIR) {
		st->st_mode = S_IFDIR | 0755;
		st->st_nlink = 2;
	} else if (ino == INO_BIG) {
		st->st_mode = S_IFREG | 0444;
		st->st_nlink = 1;
		st->st_size = BIG_SIZE;
	} else if (ino >= INO_ENT0 && ino < INO_ENT0 + nent) {
		st->st_mode = S_IFREG | 0444;
		st->st_nlink = 1;
	} else {
		return -1;
	}
	return 0;
}

static void mw_init(void *userdata, struct fuse_conn_info *conn)
{
	(void)userdata;
	fuse_set_conn_flag(conn, FUSE_CONN_FLAG_SINGLE_ISSUER);
	fuse_set_conn_flag(conn, FUSE_CONN_FLAG_NO_INTERRUPT);
	fuse_unset_feature_flag(conn, FUSE_CAP_READDIRPLUS);
	if (max_write)
		conn->max_write = max_write;
	else
		max_write = conn->max_write;
	fprintf(stderr, "mw: init max_write=%u mode=%s\n", conn->max_write, mode);
}

static void mw_destroy(void *userdata)
{
	(void)userdata;
	fprintf(stderr,
		"mw: reads=%u reads_over_max_write=%u max_read_req=%u "
		"readdirs=%u readdirs_over_max_write=%u max_readdir_req=%u "
		"reply_failures=%u\n",
		reads, reads_over, max_read_req, readdirs, readdirs_over,
		max_readdir_req, reply_fail);
}

static void mw_getattr(fuse_req_t req, fuse_ino_t ino, struct fuse_file_info *fi)
{
	struct stat st;

	(void)fi;
	if (mw_stat(ino, &st) == -1)
		fuse_reply_err(req, ENOENT);
	else
		fuse_reply_attr(req, &st, 1.0);
}

static void mw_lookup(fuse_req_t req, fuse_ino_t parent, const char *name)
{
	struct fuse_entry_param e;
	fuse_ino_t ino = 0;

	if (parent == 1 && strcmp(name, "big") == 0) {
		ino = INO_BIG;
	} else if (parent == 1 && strcmp(name, "dir") == 0) {
		ino = INO_DIR;
	} else if (parent == INO_DIR) {
		unsigned int i;

		if (sscanf(name, "entry-%08u-", &i) == 1 && i < nent)
			ino = INO_ENT0 + i;
	}
	if (!ino) {
		fuse_reply_err(req, ENOENT);
		return;
	}
	memset(&e, 0, sizeof(e));
	e.ino = ino;
	e.attr_timeout = 1.0;
	e.entry_timeout = 1.0;
	mw_stat(ino, &e.attr);
	fuse_reply_entry(req, &e);
}

static void mw_opendir(fuse_req_t req, fuse_ino_t ino, struct fuse_file_info *fi)
{
	if (ino != 1 && ino != INO_DIR)
		fuse_reply_err(req, ENOTDIR);
	else
		fuse_reply_open(req, fi);
}

/* Directory offsets are entry indexes: 0 ".", 1 "..", 2.. children */
static void mw_readdir(fuse_req_t req, fuse_ino_t ino, size_t size, off_t off,
		       struct fuse_file_info *fi)
{
	unsigned int total = ino == 1 ? 4 : nent + 2;
	char *buf;
	size_t pos = 0;
	int res;

	(void)fi;
	atomic_fetch_add(&readdirs, 1);
	note_max(&max_readdir_req, size);
	if (size > max_write)
		atomic_fetch_add(&readdirs_over, 1);

	buf = malloc(size);
	if (!buf) {
		fuse_reply_err(req, ENOMEM);
		return;
	}
	for (unsigned int i = off; i < total; i++) {
		char name[64];
		struct stat st = { 0 };
		size_t len;

		if (i == 0) {
			strcpy(name, ".");
			st.st_ino = ino;
		} else if (i == 1) {
			strcpy(name, "..");
			st.st_ino = 1;
		} else if (ino == 1) {
			strcpy(name, i == 2 ? "big" : "dir");
			st.st_ino = i == 2 ? INO_BIG : INO_DIR;
		} else {
			ent_name(name, sizeof(name), i - 2);
			st.st_ino = INO_ENT0 + i - 2;
		}
		st.st_mode = S_IFREG;
		len = fuse_add_direntry(req, buf + pos, size - pos, name, &st,
					i + 1);
		if (len > size - pos)
			break;
		pos += len;
	}
	res = fuse_reply_buf(req, buf, pos);
	if (res)
		atomic_fetch_add(&reply_fail, 1);
	free(buf);
}

static void mw_open(fuse_req_t req, fuse_ino_t ino, struct fuse_file_info *fi)
{
	if (ino == 1 || ino == INO_DIR)
		fuse_reply_err(req, EISDIR);
	else if ((fi->flags & O_ACCMODE) != O_RDONLY)
		fuse_reply_err(req, EACCES);
	else
		fuse_reply_open(req, fi);
}

static void mw_read(fuse_req_t req, fuse_ino_t ino, size_t size, off_t off,
		    struct fuse_file_info *fi)
{
	size_t len = 0;
	int res;

	(void)fi;
	atomic_fetch_add(&reads, 1);
	note_max(&max_read_req, size);
	if (size > max_write)
		atomic_fetch_add(&reads_over, 1);

	if (ino == INO_BIG && off < BIG_SIZE)
		len = BIG_SIZE - off < size ? BIG_SIZE - off : size;

	if (strcmp(mode, "fd") == 0) {
		struct fuse_bufvec bv = FUSE_BUFVEC_INIT(len);

		bv.buf[0].flags = FUSE_BUF_IS_FD | FUSE_BUF_FD_SEEK;
		bv.buf[0].fd = big_fd;
		bv.buf[0].pos = off;
		res = fuse_reply_data(req, &bv, 0);
	} else if (strcmp(mode, "data") == 0) {
		struct fuse_bufvec bv = FUSE_BUFVEC_INIT(len);

		bv.buf[0].mem = big + off;
		res = fuse_reply_data(req, &bv, 0);
	} else {
		res = fuse_reply_buf(req, len ? (char *)big + off : NULL, len);
	}
	if (res)
		atomic_fetch_add(&reply_fail, 1);
}

static void mw_getxattr(fuse_req_t req, fuse_ino_t ino, const char *name,
			size_t size)
{
	char *v;
	int res;

	(void)ino;
	if (strcmp(name, "user.big") != 0) {
		fuse_reply_err(req, ENODATA);
		return;
	}
	if (size == 0) {
		fuse_reply_xattr(req, xattr_size);
		return;
	}
	if (size < xattr_size) {
		fuse_reply_err(req, ERANGE);
		return;
	}
	v = malloc(xattr_size);
	memset(v, 'x', xattr_size);
	res = fuse_reply_buf(req, v, xattr_size);
	if (res)
		atomic_fetch_add(&reply_fail, 1);
	free(v);
}

static const struct fuse_lowlevel_ops mw_oper = {
	.init = mw_init,
	.destroy = mw_destroy,
	.lookup = mw_lookup,
	.getattr = mw_getattr,
	.opendir = mw_opendir,
	.readdir = mw_readdir,
	.open = mw_open,
	.read = mw_read,
	.getxattr = mw_getxattr,
};

int main(int argc, char *argv[])
{
	struct fuse_args args;
	struct fuse_session *se;
	struct fuse_cmdline_opts opts;
	struct fuse_loop_config *config;
	int ret = 1;

	big = malloc(BIG_SIZE);
	fill_big(big);
	if (argc == 3 && strcmp(argv[1], "--dump") == 0) {
		FILE *f = fopen(argv[2], "w");

		if (!f || fwrite(big, 1, BIG_SIZE, f) != BIG_SIZE || fclose(f))
			return 1;
		return 0;
	}

	if (getenv("MW_MAX_WRITE"))
		max_write = strtoul(getenv("MW_MAX_WRITE"), NULL, 0);
	if (getenv("MW_MODE"))
		mode = getenv("MW_MODE");
	if (getenv("MW_NENT"))
		nent = strtoul(getenv("MW_NENT"), NULL, 0);
	if (getenv("MW_XATTR"))
		xattr_size = strtoul(getenv("MW_XATTR"), NULL, 0);

	big_fd = memfd_create("big", 0);
	if (big_fd < 0 || write(big_fd, big, BIG_SIZE) != BIG_SIZE) {
		perror("memfd");
		return 1;
	}

	args = (struct fuse_args)FUSE_ARGS_INIT(argc, argv);
	if (fuse_parse_cmdline(&args, &opts) != 0 || !opts.mountpoint)
		return 1;
	se = fuse_session_new(&args, &mw_oper, sizeof(mw_oper), NULL);
	if (!se)
		goto out;
	if (fuse_set_signal_handlers(se) != 0)
		goto out_destroy;
	if (fuse_session_mount(se, opts.mountpoint) != 0)
		goto out_signals;

	config = fuse_loop_cfg_create();
	fuse_loop_cfg_set_max_threads(config, opts.max_threads);
	ret = fuse_session_loop_mt(se, config);
	fuse_loop_cfg_destroy(config);

	fuse_session_unmount(se);
out_signals:
	fuse_remove_signal_handlers(se);
out_destroy:
	fuse_session_destroy(se);
out:
	free(opts.mountpoint);
	fuse_opt_free_args(&args);
	close(big_fd);
	free(big);
	return ret ? 1 : 0;
}
