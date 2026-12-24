// fjprobe: small probe used inside and outside firejail sandboxes.
// Every check runs in a forked child, so a seccomp kill only ends that child.
// Output: one TSV line per check: <group> <name> <result>
//   result = ok | errno:<NAME> | KILLED:<sig> | ret:<n>
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <sys/shm.h>
#include <sys/ipc.h>
#include <unistd.h>

static const char *ename(int e) {
	static char buf[32];
	const char *n = strerrorname_np(e);
	if (n) return n;
	snprintf(buf, sizeof buf, "%d", e);
	return buf;
}

typedef long (*fn_t)(void);

static void run(const char *group, const char *name, fn_t fn) {
	fflush(stdout);
	int pfd[2];
	if (pipe(pfd)) { perror("pipe"); exit(2); }
	pid_t pid = fork();
	if (pid < 0) { perror("fork"); exit(2); }
	if (pid == 0) {
		close(pfd[0]);
		errno = 0;
		long r = fn();
		char out[64];
		if (r == -1 && errno)
			snprintf(out, sizeof out, "errno:%s", ename(errno));
		else if (r == 0)
			snprintf(out, sizeof out, "ok");
		else
			snprintf(out, sizeof out, "ret:%ld", r);
		if (write(pfd[1], out, strlen(out)) < 0) {}
		_exit(0);
	}
	close(pfd[1]);
	char out[64] = {0};
	ssize_t n = read(pfd[0], out, sizeof out - 1);
	close(pfd[0]);
	int st = 0;
	waitpid(pid, &st, 0);
	if (WIFSIGNALED(st))
		printf("%s\t%s\tKILLED:%s\n", group, name, sigabbrev_np(WTERMSIG(st)) ? sigabbrev_np(WTERMSIG(st)) : "?");
	else if (n > 0)
		printf("%s\t%s\t%s\n", group, name, out);
	else
		printf("%s\t%s\tnoresult\n", group, name);
}

/* syscall numbers >= 424 are the same on x86_64 and the generic table (aarch64, riscv64, ...) */
#ifndef SYS_open_tree
#define SYS_open_tree 428
#endif
#ifndef SYS_move_mount
#define SYS_move_mount 429
#endif
#ifndef SYS_fsopen
#define SYS_fsopen 430
#endif
#ifndef SYS_fsconfig
#define SYS_fsconfig 431
#endif
#ifndef SYS_fsmount
#define SYS_fsmount 432
#endif
#ifndef SYS_fspick
#define SYS_fspick 433
#endif
#ifndef SYS_clone3
#define SYS_clone3 435
#endif
#ifndef SYS_pidfd_getfd
#define SYS_pidfd_getfd 438
#endif
#ifndef SYS_mount_setattr
#define SYS_mount_setattr 442
#endif
#ifndef SYS_memfd_secret
#define SYS_memfd_secret 447
#endif
#ifndef SYS_statmount
#define SYS_statmount 457
#endif
#ifndef SYS_listmount
#define SYS_listmount 458
#endif
#ifndef SYS_open_tree_attr
#define SYS_open_tree_attr 467
#endif

#define S(name, expr) static long t_##name(void) { return (expr); }
/* invalid or harmless arguments only */
S(mount, syscall(SYS_mount, NULL, NULL, NULL, 0, NULL))
S(umount2, syscall(SYS_umount2, NULL, 0))
S(pivot_root, syscall(SYS_pivot_root, NULL, NULL))
S(chroot, syscall(SYS_chroot, NULL))
S(open_tree, syscall(SYS_open_tree, -1, NULL, 0))
S(move_mount, syscall(SYS_move_mount, -1, NULL, -1, NULL, 0))
S(fsopen, syscall(SYS_fsopen, NULL, 0))
S(fsconfig, syscall(SYS_fsconfig, -1, 0, NULL, NULL, 0))
S(fsmount, syscall(SYS_fsmount, -1, 0, 0))
S(fspick, syscall(SYS_fspick, -1, NULL, 0))
S(mount_setattr, syscall(SYS_mount_setattr, -1, NULL, 0, NULL, 0))
S(statmount, syscall(SYS_statmount, NULL, NULL, 0, 0))
S(listmount, syscall(SYS_listmount, NULL, NULL, 0, 0))
S(open_tree_attr, syscall(SYS_open_tree_attr, -1, NULL, 0, NULL, 0))
S(swapon, syscall(SYS_swapon, NULL, 0))
S(swapoff, syscall(SYS_swapoff, NULL))
S(reboot, syscall(SYS_reboot, 0, 0, 0, NULL))
S(kexec_load, syscall(SYS_kexec_load, 0, 0, NULL, 0))
#ifdef SYS_kexec_file_load
S(kexec_file_load, syscall(SYS_kexec_file_load, -1, -1, 0, NULL, 0))
#endif
S(init_module, syscall(SYS_init_module, NULL, 0, NULL))
S(finit_module, syscall(SYS_finit_module, -1, NULL, 0))
S(delete_module, syscall(SYS_delete_module, NULL, 0))
S(ptrace, syscall(SYS_ptrace, -1, 0, NULL, NULL))
S(process_vm_readv, syscall(SYS_process_vm_readv, 0, NULL, 0, NULL, 0, 0))
S(process_vm_writev, syscall(SYS_process_vm_writev, 0, NULL, 0, NULL, 0, 0))
S(perf_event_open, syscall(SYS_perf_event_open, NULL, 0, -1, -1, 0))
S(bpf, syscall(SYS_bpf, -1, NULL, 0))
S(userfaultfd, syscall(SYS_userfaultfd, -1))
S(add_key, syscall(SYS_add_key, NULL, NULL, NULL, 0, 0))
S(keyctl, syscall(SYS_keyctl, -1, 0, 0, 0, 0))
S(request_key, syscall(SYS_request_key, NULL, NULL, NULL, 0))
S(open_by_handle_at, syscall(SYS_open_by_handle_at, -1, NULL, 0))
S(name_to_handle_at, syscall(SYS_name_to_handle_at, -1, NULL, NULL, NULL, -1))
S(fanotify_init, syscall(SYS_fanotify_init, 0xffffffff, 0))
S(io_setup, syscall(SYS_io_setup, 0, NULL))
#ifdef SYS_io_uring_setup
S(io_uring_setup, syscall(SYS_io_uring_setup, 0, NULL))
#endif
S(syslog, syscall(SYS_syslog, -1, NULL, 0))
S(acct, syscall(SYS_acct, (void*)1))
S(settimeofday, syscall(SYS_settimeofday, (void*)1, NULL))
S(clock_settime, syscall(SYS_clock_settime, -1, NULL))
S(clock_adjtime, syscall(SYS_clock_adjtime, -1, NULL))
S(adjtimex, syscall(SYS_adjtimex, NULL))
S(sethostname, syscall(SYS_sethostname, NULL, (size_t)-1))
S(setdomainname, syscall(SYS_setdomainname, NULL, (size_t)-1))
S(ioprio_set, syscall(SYS_ioprio_set, -1, -1, -1))
S(mbind, syscall(SYS_mbind, NULL, 0, -1, NULL, 0, 0))
S(set_mempolicy, syscall(SYS_set_mempolicy, -1, NULL, 0))
S(migrate_pages, syscall(SYS_migrate_pages, -1, 0, NULL, NULL))
S(move_pages, syscall(SYS_move_pages, -1, 0, NULL, NULL, NULL, 0))
S(quotactl, syscall(SYS_quotactl, 0, NULL, 0, NULL))
S(vhangup, syscall(SYS_vhangup))
S(personality, syscall(SYS_personality, 0xffffffffUL))
S(unshare0, syscall(SYS_unshare, 0))
S(setns_bad, syscall(SYS_setns, -1, 0))
S(clone3_null, syscall(SYS_clone3, NULL, 0))
S(pidfd_getfd, syscall(SYS_pidfd_getfd, -1, -1, 0))
S(memfd_secret, syscall(SYS_memfd_secret, 0xffffffff))
#ifdef SYS_iopl
S(iopl, syscall(SYS_iopl, 4))
#endif
#ifdef SYS_ioperm
S(ioperm, syscall(SYS_ioperm, 0x10000, 1, 1))
#endif
#ifdef SYS_modify_ldt
S(modify_ldt, syscall(SYS_modify_ldt, 99, NULL, 0))
#endif
#ifdef SYS_uselib
S(uselib, syscall(SYS_uselib, NULL))
#endif
#ifdef SYS_ustat
S(ustat, syscall(SYS_ustat, 0, NULL))
#endif
#ifdef SYS_sysfs
S(sysfs, syscall(SYS_sysfs, 99, 0, 0))
#endif
#ifdef SYS__sysctl
S(_sysctl, syscall(SYS__sysctl, NULL))
#endif
#ifdef SYS_vm86
S(vm86, syscall(SYS_vm86, 0, NULL))
#endif
S(get_mempolicy, syscall(SYS_get_mempolicy, NULL, NULL, 0, NULL, 0))
S(kcmp, syscall(SYS_kcmp, -1, -1, 99, 0, 0))

#define R(name) run("sys", #name, t_##name)
static void do_sys(void) {
	R(mount); R(umount2); R(pivot_root); R(chroot); R(open_tree); R(move_mount);
	R(fsopen); R(fsconfig); R(fsmount); R(fspick); R(mount_setattr); R(statmount);
	R(listmount); R(open_tree_attr); R(swapon); R(swapoff); R(reboot); R(kexec_load);
#ifdef SYS_kexec_file_load
	R(kexec_file_load);
#endif
	R(init_module); R(finit_module); R(delete_module); R(ptrace); R(process_vm_readv);
	R(process_vm_writev); R(perf_event_open); R(bpf); R(userfaultfd); R(add_key);
	R(keyctl); R(request_key); R(open_by_handle_at); R(name_to_handle_at);
	R(fanotify_init); R(io_setup);
#ifdef SYS_io_uring_setup
	R(io_uring_setup);
#endif
	R(syslog); R(acct); R(settimeofday); R(clock_settime); R(clock_adjtime); R(adjtimex);
	R(sethostname); R(setdomainname); R(ioprio_set); R(mbind); R(set_mempolicy);
	R(migrate_pages); R(move_pages); R(quotactl); R(vhangup); R(personality);
	R(unshare0); R(setns_bad); R(clone3_null); R(pidfd_getfd); R(memfd_secret);
#ifdef SYS_iopl
	R(iopl);
#endif
#ifdef SYS_ioperm
	R(ioperm);
#endif
#ifdef SYS_modify_ldt
	R(modify_ldt);
#endif
#ifdef SYS_uselib
	R(uselib);
#endif
#ifdef SYS_ustat
	R(ustat);
#endif
#ifdef SYS_sysfs
	R(sysfs);
#endif
#ifdef SYS__sysctl
	R(_sysctl);
#endif
#ifdef SYS_vm86
	R(vm86);
#endif
	R(get_mempolicy); R(kcmp);
}

/* memory-deny-write-execute */
static long m_mmap_wx(void) { void *p = mmap(NULL, 4096, PROT_READ|PROT_WRITE|PROT_EXEC, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0); return p == MAP_FAILED ? -1 : 0; }
static long m_mprotect_x(void) { void *p = mmap(NULL, 4096, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0); if (p == MAP_FAILED) return -1; return mprotect(p, 4096, PROT_READ|PROT_EXEC); }
static long m_pkey_mprotect_x(void) { void *p = mmap(NULL, 4096, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0); if (p == MAP_FAILED) return -1; return syscall(SYS_pkey_mprotect, p, 4096, PROT_READ|PROT_EXEC, -1); }
static long m_memfd_create(void) { int fd = memfd_create("x", 0); return fd < 0 ? -1 : 0; }
static long m_memfd_exec(void) { int fd = memfd_create("x", 0); if (fd < 0) return -1; if (ftruncate(fd, 4096)) return -1; void *p = mmap(NULL, 4096, PROT_READ|PROT_EXEC, MAP_SHARED, fd, 0); return p == MAP_FAILED ? -1 : 0; }
static long m_shmat_exec(void) { int id = shmget(IPC_PRIVATE, 4096, IPC_CREAT|0600); if (id < 0) return -1; void *p = shmat(id, NULL, SHM_EXEC); shmctl(id, IPC_RMID, NULL); return p == (void*)-1 ? -1 : 0; }
static long m_mmap_rx_anon(void) { void *p = mmap(NULL, 4096, PROT_READ|PROT_EXEC, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0); return p == MAP_FAILED ? -1 : 0; }
static long m_mmap_rw(void) { void *p = mmap(NULL, 4096, PROT_READ|PROT_WRITE, MAP_PRIVATE|MAP_ANONYMOUS, -1, 0); return p == MAP_FAILED ? -1 : 0; }
static void do_mdwe(void) {
	run("mdwe", "mmap_rwx_anon", m_mmap_wx);
	run("mdwe", "mprotect_rw_to_rx", m_mprotect_x);
	run("mdwe", "pkey_mprotect_rw_to_rx", m_pkey_mprotect_x);
	run("mdwe", "memfd_create", m_memfd_create);
	run("mdwe", "memfd_mmap_exec", m_memfd_exec);
	run("mdwe", "shmat_shm_exec", m_shmat_exec);
	run("mdwe", "mmap_rx_anon", m_mmap_rx_anon);
	run("mdwe", "mmap_rw_anon(control)", m_mmap_rw);
}

/* restrict-namespaces */
static long n_unshare_user(void) { return syscall(SYS_unshare, CLONE_NEWUSER); }
static long n_unshare_net(void) { return syscall(SYS_unshare, CLONE_NEWNET); }
static long n_unshare_mnt(void) { return syscall(SYS_unshare, CLONE_NEWNS); }
static long n_unshare_ipc(void) { return syscall(SYS_unshare, CLONE_NEWIPC); }
static long n_unshare_uts(void) { return syscall(SYS_unshare, CLONE_NEWUTS); }
static long n_unshare_pid(void) { return syscall(SYS_unshare, CLONE_NEWPID); }
static long n_unshare_cgroup(void) { return syscall(SYS_unshare, CLONE_NEWCGROUP); }
static long n_unshare_time(void) { return syscall(SYS_unshare, 0x00000080 /* CLONE_NEWTIME */); }
static long n_clone_user(void) {
	long r = syscall(SYS_clone, CLONE_NEWUSER | SIGCHLD, 0, 0, 0, 0);
	if (r == 0) _exit(0);
	if (r > 0) { waitpid(r, NULL, 0); return 0; }
	return -1;
}
struct clone_args_x { uint64_t flags, pidfd, child_tid, parent_tid, exit_signal, stack, stack_size, tls; };
static long n_clone3_user(void) {
	struct clone_args_x a; memset(&a, 0, sizeof a); a.flags = CLONE_NEWUSER; a.exit_signal = SIGCHLD;
	long r = syscall(SYS_clone3, &a, sizeof a);
	if (r == 0) _exit(0);
	if (r > 0) { waitpid(r, NULL, 0); return 0; }
	return -1;
}
static long n_clone3_plain(void) {
	struct clone_args_x a; memset(&a, 0, sizeof a); a.exit_signal = SIGCHLD;
	long r = syscall(SYS_clone3, &a, sizeof a);
	if (r == 0) _exit(0);
	if (r > 0) { waitpid(r, NULL, 0); return 0; }
	return -1;
}
static long n_setns_net(void) { int fd = open("/proc/self/ns/net", O_RDONLY); if (fd < 0) return -1; return syscall(SYS_setns, fd, CLONE_NEWNET); }
static long n_fork_control(void) { pid_t p = fork(); if (p == 0) _exit(0); if (p > 0) { waitpid(p, NULL, 0); return 0; } return -1; }
static void do_ns(void) {
	run("ns", "unshare(NEWUSER)", n_unshare_user);
	run("ns", "unshare(NEWNET)", n_unshare_net);
	run("ns", "unshare(NEWNS)", n_unshare_mnt);
	run("ns", "unshare(NEWIPC)", n_unshare_ipc);
	run("ns", "unshare(NEWUTS)", n_unshare_uts);
	run("ns", "unshare(NEWPID)", n_unshare_pid);
	run("ns", "unshare(NEWCGROUP)", n_unshare_cgroup);
	run("ns", "unshare(NEWTIME)", n_unshare_time);
	run("ns", "clone(NEWUSER)", n_clone_user);
	run("ns", "clone3(NEWUSER)", n_clone3_user);
	run("ns", "clone3(plain)", n_clone3_plain);
	run("ns", "setns(net)", n_setns_net);
	run("ns", "fork(control)", n_fork_control);
}

/* protocol filter */
static int fam;
static int typ;
static long p_socket(void) { int s = socket(fam, typ, 0); return s < 0 ? -1 : 0; }
static void do_proto(void) {
	struct { const char *n; int f; int t; } l[] = {
		{"AF_UNIX/stream", AF_UNIX, SOCK_STREAM}, {"AF_INET/dgram", AF_INET, SOCK_DGRAM},
		{"AF_INET6/dgram", AF_INET6, SOCK_DGRAM}, {"AF_NETLINK/raw", AF_NETLINK, SOCK_RAW},
		{"AF_PACKET/raw", AF_PACKET, SOCK_RAW}, {"AF_BLUETOOTH", 31, SOCK_STREAM},
		{"AF_VSOCK", 40, SOCK_STREAM}, {"AF_ALG", 38, SOCK_SEQPACKET}, {"AF_XDP", 44, SOCK_RAW},
		{"AF_UNIX/stream|CLOEXEC", AF_UNIX, SOCK_STREAM|SOCK_CLOEXEC},
		{"AF_INET/stream|NONBLOCK|CLOEXEC", AF_INET, SOCK_STREAM|SOCK_NONBLOCK|SOCK_CLOEXEC},
		{"AF_NETLINK/raw|CLOEXEC", AF_NETLINK, SOCK_RAW|SOCK_CLOEXEC},
	};
	for (size_t i = 0; i < sizeof l / sizeof l[0]; i++) { fam = l[i].f; typ = l[i].t; run("proto", l[i].n, p_socket); }
}

int main(int argc, char **argv) {
	setvbuf(stdout, NULL, _IOLBF, 0);
	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "sys")) do_sys();
		else if (!strcmp(argv[i], "mdwe")) do_mdwe();
		else if (!strcmp(argv[i], "ns")) do_ns();
		else if (!strcmp(argv[i], "proto")) do_proto();
		else { fprintf(stderr, "unknown group %s\n", argv[i]); return 2; }
	}
	return 0;
}
