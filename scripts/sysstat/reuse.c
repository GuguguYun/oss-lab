/*
 * Start a thread and print "ready <pid> <tid>". When a line is read on
 * stdin, let the thread exit, then fork children until one gets the
 * thread's old TID as its PID (using ns_last_pid, needs root), print
 * "reused <tid>" and wait to be killed.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

static int pfd[2];
static volatile pid_t tid;

static void *thr(void *arg)
{
	char c;

	(void) arg;
	tid = syscall(SYS_gettid);
	if (read(pfd[0], &c, 1) < 0)
		perror("read");
	return NULL;
}

int main(void)
{
	pthread_t t;
	char line[16];
	int i, fd;

	if (pipe(pfd) || pthread_create(&t, NULL, thr, NULL))
		return 1;
	while (!tid)
		usleep(1000);
	printf("ready %d %d\n", getpid(), tid);
	fflush(stdout);

	if (!fgets(line, sizeof(line), stdin))
		return 1;
	if (write(pfd[1], "x", 1) != 1)
		return 1;
	pthread_join(t, NULL);

	for (i = 0; i < 2000; i++) {
		pid_t c;

		fd = open("/proc/sys/kernel/ns_last_pid", O_WRONLY);
		if (fd < 0) {
			perror("ns_last_pid");
			return 1;
		}
		dprintf(fd, "%d", tid - 1);
		close(fd);
		c = fork();
		if (c == 0) {
			if (getpid() == tid)
				for (;;)
					pause();
			_exit(0);
		}
		if (c == tid) {
			printf("reused %d after %d tries\n", c, i + 1);
			fflush(stdout);
			for (;;)
				pause();
		}
		waitpid(c, NULL, 0);
		usleep(500);
	}
	printf("failed\n");
	fflush(stdout);
	return 1;
}
