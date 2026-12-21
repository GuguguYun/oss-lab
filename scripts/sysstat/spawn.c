/*
 * Create N idle threads in this process ("threads N") or N idle child
 * processes ("procs N"), print "ready N" and wait to be killed.
 */
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void *idle(void *arg)
{
	(void) arg;
	for (;;)
		pause();
	return NULL;
}

int main(int argc, char **argv)
{
	long i, n;

	if (argc != 3)
		return 2;
	n = atol(argv[2]);
	if (!strcmp(argv[1], "threads")) {
		pthread_attr_t at;

		pthread_attr_init(&at);
		pthread_attr_setstacksize(&at, 64 * 1024);
		for (i = 0; i < n; i++) {
			pthread_t t;
			int e = pthread_create(&t, &at, idle, NULL);

			if (e) {
				fprintf(stderr, "pthread_create #%ld: %s\n", i, strerror(e));
				return 1;
			}
		}
	} else {
		for (i = 0; i < n; i++) {
			pid_t p = fork();

			if (p < 0) {
				perror("fork");
				return 1;
			}
			if (p == 0)
				for (;;)
					pause();
		}
	}
	printf("ready %ld\n", n);
	fflush(stdout);
	for (;;)
		pause();
}
