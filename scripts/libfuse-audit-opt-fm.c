/*
 * Run the setuid fusermount3 the way libfuse does (a socketpair handed over
 * in _FUSE_COMMFD) with a generated -o string, and time it.
 *
 *   opt-fm <fusermount3> <mountpoint> <mode> <n>
 *
 * Prints "fm <mode> <n> <optlen> <seconds> <child_maxrss_kb> <exit> <gotfd>".
 * A received /dev/fuse fd is closed at once, so a successful mount is left
 * behind for the caller to unmount.
 *
 * Modes (n = count or bytes):
 *   xopts      x-a,x-a,...            n "x-" options
 *   xlong      x-<n bytes>            one long "x-" option
 *   nosuid     nosuid,nosuid,...      n mount flags
 *   fsname     fsname=<n bytes>
 *   fsesc      fsname=\,\,...         n escaped commas in fsname
 *   subesc     subtype=a\,b...        n escaped commas in subtype
 *   raw        the string in $FM_OPTS (n unused)
 */
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <time.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <sys/resource.h>

static char *repeat(const char *head, const char *unit, const char *sep, long n)
{
	size_t hl = strlen(head), ul = strlen(unit), sl = strlen(sep);
	char *s = malloc(hl + n * (ul + sl) + 1), *p = s;

	memcpy(p, head, hl);
	p += hl;
	for (long i = 0; i < n; i++) {
		if (i && sl) {
			memcpy(p, sep, sl);
			p += sl;
		}
		memcpy(p, unit, ul);
		p += ul;
	}
	*p = '\0';
	return s;
}

static int recv_fd(int sock)
{
	char buf[1], cbuf[CMSG_SPACE(sizeof(int))];
	struct iovec iov = { buf, 1 };
	struct msghdr msg = { .msg_iov = &iov, .msg_iovlen = 1,
			      .msg_control = cbuf, .msg_controllen = sizeof(cbuf) };
	struct cmsghdr *c;

	if (recvmsg(sock, &msg, 0) <= 0)
		return -1;
	c = CMSG_FIRSTHDR(&msg);
	if (!c || c->cmsg_type != SCM_RIGHTS)
		return -1;
	return *(int *)CMSG_DATA(c);
}

int main(int argc, char **argv)
{
	const char *fm, *mnt, *mode;
	long n;
	char *opts, envbuf[32];
	int sv[2], status, fd;
	struct timespec t0, t1;
	struct rusage ru;
	pid_t pid;

	if (argc < 5) {
		fprintf(stderr, "usage: %s fusermount3 mnt mode n\n", argv[0]);
		return 2;
	}
	fm = argv[1];
	mnt = argv[2];
	mode = argv[3];
	n = atol(argv[4]);

	if (!strcmp(mode, "xopts"))
		opts = repeat("", "x-a", ",", n);
	else if (!strcmp(mode, "xlong"))
		opts = repeat("x-", "a", "", n);
	else if (!strcmp(mode, "nosuid"))
		opts = repeat("", "nosuid", ",", n);
	else if (!strcmp(mode, "fsname"))
		opts = repeat("fsname=", "a", "", n);
	else if (!strcmp(mode, "fsesc"))
		opts = repeat("fsname=", "\\,", "", n);
	else if (!strcmp(mode, "subesc"))
		opts = repeat("subtype=a", "\\,b", "", n);
	else if (!strcmp(mode, "raw"))
		opts = strdup(getenv("FM_OPTS") ? getenv("FM_OPTS") : "");
	else {
		fprintf(stderr, "unknown mode %s\n", mode);
		return 2;
	}

	if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == -1) {
		perror("socketpair");
		return 2;
	}
	snprintf(envbuf, sizeof(envbuf), "%i", sv[0]);
	setenv("_FUSE_COMMFD", envbuf, 1);

	clock_gettime(CLOCK_MONOTONIC, &t0);
	pid = fork();
	if (pid == 0) {
		close(sv[1]);
		execl(fm, fm, "-o", opts, "--", mnt, (char *)NULL);
		perror("exec");
		_exit(127);
	}
	close(sv[0]);
	fd = recv_fd(sv[1]);
	if (fd >= 0)
		close(fd);
	close(sv[1]);
	wait4(pid, &status, 0, &ru);
	clock_gettime(CLOCK_MONOTONIC, &t1);

	printf("fm %s %ld %zu %.3f %ld %d %d\n", mode, n, strlen(opts),
	       (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) / 1e9,
	       ru.ru_maxrss,
	       WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status),
	       fd >= 0);
	free(opts);
	return 0;
}
