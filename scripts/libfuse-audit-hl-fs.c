/*
 * Synthetic high-level FUSE file system for the libfuse lib/fuse.c audit.
 * Nothing is stored; the tree is computed from the path:
 *
 *   /big/fNNNNNNNN   HLFS_N regular files (default 1000)
 *   /d/d/.../d       a chain of HLFS_DEPTH directories (default 0)
 *   /d/.../d/x       one regular file in every chain directory
 *
 * HLFS_OFFSETS=1 makes readdir pass real offsets to the filler (the
 * "offset mode"); otherwise it passes 0 for every entry, like
 * example/passthrough.c and sshfs do.  HLFS_PLUS=1 adds FUSE_FILL_DIR_PLUS.
 */
#define FUSE_USE_VERSION 31

#include <fuse.h>
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

static unsigned long n_big = 1000;
static unsigned long depth;
static int offsets;
static int plus;

static void fill_stat(struct stat *st, int dir)
{
	memset(st, 0, sizeof(*st));
	st->st_mode = dir ? S_IFDIR | 0755 : S_IFREG | 0644;
	st->st_nlink = dir ? 2 : 1;
}

/* 1 dir, 0 file, -1 missing */
static int classify(const char *path)
{
	unsigned long i, lvl = 0;
	const char *p;

	if (strcmp(path, "/") == 0 || strcmp(path, "/big") == 0)
		return 1;
	if (strncmp(path, "/big/f", 6) == 0) {
		char *end;

		if (strlen(path + 6) != 8)
			return -1;
		i = strtoul(path + 6, &end, 10);
		return (*end == '\0' && i < n_big) ? 0 : -1;
	}
	for (p = path; strncmp(p, "/d", 2) == 0 && (p[2] == '/' || !p[2]);
	     p += 2)
		lvl++;
	if (lvl == 0 || lvl > depth)
		return -1;
	if (!*p)
		return 1;
	return strcmp(p, "/x") == 0 ? 0 : -1;
}

static int hl_getattr(const char *path, struct stat *st,
		      struct fuse_file_info *fi)
{
	int c = classify(path);

	(void) fi;
	if (c < 0)
		return -ENOENT;
	fill_stat(st, c);
	return 0;
}

static int hl_readdir(const char *path, void *buf, fuse_fill_dir_t filler,
		      off_t off, struct fuse_file_info *fi,
		      enum fuse_readdir_flags flags)
{
	enum fuse_fill_dir_flags ff = plus ? FUSE_FILL_DIR_PLUS : 0;
	struct stat st;
	char name[16];

	(void) fi;
	(void) flags;
	if (classify(path) != 1)
		return -ENOTDIR;

	if (strcmp(path, "/big") == 0) {
		unsigned long i;

		fill_stat(&st, 0);
		for (i = offsets ? off : 0; i < n_big; i++) {
			snprintf(name, sizeof(name), "f%08lu", i);
			if (filler(buf, name, &st, offsets ? i + 1 : 0, ff))
				break;
		}
		return 0;
	}
	/* small directories: no offsets */
	fill_stat(&st, 1);
	filler(buf, ".", &st, 0, 0);
	filler(buf, "..", &st, 0, 0);
	if (strcmp(path, "/") == 0) {
		filler(buf, "big", &st, 0, ff);
		if (depth)
			filler(buf, "d", &st, 0, ff);
	} else {
		/* a chain directory at level strlen(path) / 2 */
		if (strlen(path) / 2 < depth)
			filler(buf, "d", &st, 0, ff);
		fill_stat(&st, 0);
		filler(buf, "x", &st, 0, ff);
	}
	return 0;
}

static int hl_open(const char *path, struct fuse_file_info *fi)
{
	(void) fi;
	return classify(path) == 0 ? 0 : -ENOENT;
}

static int hl_read(const char *path, char *buf, size_t size, off_t off,
		   struct fuse_file_info *fi)
{
	(void) path; (void) buf; (void) size; (void) off; (void) fi;
	return 0;
}

static const struct fuse_operations hl_ops = {
	.getattr = hl_getattr,
	.readdir = hl_readdir,
	.open    = hl_open,
	.read    = hl_read,
};

int main(int argc, char *argv[])
{
	const char *s;

	if ((s = getenv("HLFS_N")))
		n_big = strtoul(s, NULL, 10);
	if ((s = getenv("HLFS_DEPTH")))
		depth = strtoul(s, NULL, 10);
	offsets = (s = getenv("HLFS_OFFSETS")) && *s == '1';
	plus = (s = getenv("HLFS_PLUS")) && *s == '1';
	return fuse_main(argc, argv, &hl_ops, NULL);
}
