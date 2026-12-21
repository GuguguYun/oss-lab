/* daemon-storm.c - open/close one file in a loop for a number of seconds.
 * usage: daemon-storm <file> <seconds>
 * Prints the number of open calls made. */
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv)
{
	struct timespec start, now;
	unsigned long n = 0;
	double secs;

	if (argc != 3)
		return 2;
	secs = atof(argv[2]);
	clock_gettime(CLOCK_MONOTONIC, &start);
	for (;;) {
		int fd = open(argv[1], O_RDONLY);

		if (fd >= 0)
			close(fd);
		n++;
		if ((n & 255) == 0) {
			clock_gettime(CLOCK_MONOTONIC, &now);
			if (now.tv_sec - start.tv_sec +
			    (now.tv_nsec - start.tv_nsec) / 1e9 >= secs)
				break;
		}
	}
	printf("%lu\n", n);
	return 0;
}
