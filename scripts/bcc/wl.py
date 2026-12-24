#!/usr/bin/env python3
"""Known workloads for the bcc tool probes (scripts/bcc/explore.sh).

Each subcommand does a fixed, small amount of work and prints what it did
("truth" lines) so that a tool's output can be compared with it.
Run as root from explore.sh; WL_DIR is the scratch directory.
"""
import os, sys, time, signal, socket, subprocess, threading, ctypes, errno

D = os.environ.get("WL_DIR", "/tmp/bccw")
os.makedirs(D, exist_ok=True)
libc = ctypes.CDLL(None, use_errno=True)


def truth(*a):
    print("TRUTH", *a, flush=True)


def w_exec():
    for i in range(20):
        subprocess.run(["/bin/echo", "probe-arg-%d" % i, "second"], stdout=subprocess.DEVNULL)
    truth("exec /bin/echo probe-arg-N second x20")
    try:
        subprocess.run(["/nonexistent/probe-missing"])
    except FileNotFoundError:
        truth("exec /nonexistent/probe-missing ENOENT x1")
    many = ["/bin/true"] + ["a%d" % i for i in range(40)]
    subprocess.run(many)
    truth("exec /bin/true a0..a39 (40 args) x1")
    subprocess.run(["/bin/true", "L" * 300])
    truth("exec /bin/true <300-char arg> x1")
    subprocess.run(["/bin/sh", "-c", "exec /bin/true probe-sh-exec"])
    truth("exec /bin/sh -c ... then /bin/true probe-sh-exec x1")


def _child(code):
    pid = os.fork()
    if pid == 0:
        if code == "kill9":
            os.kill(os.getpid(), signal.SIGKILL)
        if code == "term":
            os.kill(os.getpid(), signal.SIGTERM)
        if code == "abrt":
            signal.signal(signal.SIGABRT, signal.SIG_DFL)
            os.abort()
        os._exit(int(code))
    os.waitpid(pid, 0)
    return pid


def w_exit():
    for code in ["0", "3", "255", "kill9", "term", "abrt"]:
        truth("exit child pid=%d how=%s" % (_child(code), code))
    def t():
        time.sleep(0.05)
    th = threading.Thread(target=t)
    th.start(); th.join()
    truth("thread exit x1 (pid %d)" % os.getpid())


def w_open():
    p = os.path.join(D, "known-open.txt")
    with open(p, "w") as f:
        f.write("x")
    for i in range(5):
        os.close(os.open(p, os.O_RDONLY))
    truth("open %s O_RDONLY x5" % p)
    for i in range(3):
        try:
            os.open(os.path.join(D, "nope-%d" % i), os.O_RDONLY)
        except FileNotFoundError:
            pass
    truth("open %s/nope-0..2 ENOENT x3" % D)
    q = os.path.join(D, "created.txt")
    os.close(os.open(q, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o640))
    truth("open %s O_WRONLY|O_CREAT|O_TRUNC 0640 x1" % q)
    # relative path through a dirfd
    dfd = os.open(D, os.O_RDONLY | os.O_DIRECTORY)
    os.close(os.open("known-open.txt", os.O_RDONLY, dir_fd=dfd))
    os.close(dfd)
    truth("openat(dirfd=%s, known-open.txt) x1" % D)
    # a long path (~500 chars)
    deep = D
    for i in range(10):
        deep = os.path.join(deep, "d%02d_" % i + "x" * 44)
    os.makedirs(deep, exist_ok=True)
    lp = os.path.join(deep, "long.txt")
    with open(lp, "w") as f:
        f.write("y")
    truth("open long path len=%d (create) x1" % len(lp))
    os.close(os.open(lp, os.O_RDONLY))
    truth("open long path len=%d O_RDONLY x1" % len(lp))
    os.chdir(deep)
    os.close(os.open("long.txt", os.O_RDONLY))
    truth("open relative long.txt with cwd len=%d x1" % len(deep))


def w_stat():
    p = os.path.join(D, "known-stat.txt")
    open(p, "w").close()
    for i in range(4):
        os.stat(p)
    truth("stat %s x4" % p)
    for i in range(2):
        try:
            os.stat(os.path.join(D, "nostat-%d" % i))
        except FileNotFoundError:
            pass
    truth("stat %s/nostat-0..1 ENOENT x2" % D)
    os.lstat(p)
    truth("lstat %s x1" % p)


def w_filelife():
    p = os.path.join(D, "lifetime-1500ms")
    with open(p, "w") as f:
        f.write("z" * 1234)
    time.sleep(1.5)
    os.unlink(p)
    truth("file %s created, 1234 bytes, deleted after 1.5 s" % p)
    q = os.path.join(D, "lifetime-0ms")
    open(q, "w").close()
    os.unlink(q)
    truth("file %s created and deleted at once" % q)


def w_signal():
    s = subprocess.Popen(["/bin/sleep", "30"])
    time.sleep(0.1)
    os.kill(s.pid, signal.SIGUSR1)  # default action: terminate
    s.wait()
    truth("kill(%d, SIGUSR1=10) from pid %d" % (s.pid, os.getpid()))
    s = subprocess.Popen(["/bin/sleep", "30"])
    time.sleep(0.1)
    os.kill(s.pid, signal.SIGTERM)
    s.wait()
    truth("kill(%d, SIGTERM=15)" % s.pid)
    try:
        os.kill(4000000, signal.SIGTERM)
    except ProcessLookupError:
        truth("kill(4000000, SIGTERM) ESRCH")
    signal.signal(signal.SIGUSR2, lambda *a: None)
    signal.pthread_kill(threading.get_ident(), signal.SIGUSR2)
    truth("tgkill(self, SIGUSR2=12)")
    os.kill(os.getpid(), 0)
    truth("kill(self, 0) x1")


def sh(cmd):
    r = subprocess.run(cmd, shell=True, capture_output=True, text=True)
    return r.returncode, (r.stdout + r.stderr).strip()


def w_mount():
    m = os.path.join(D, "mnt")
    os.makedirs(m, exist_ok=True)
    rc, o = sh("mount -t tmpfs -o size=1m,mode=0755 probe-tmpfs %s" % m)
    truth("mount -t tmpfs -o size=1m,mode=0755 probe-tmpfs %s rc=%d" % (m, rc))
    rc, o = sh("mount -o remount,ro %s" % m)
    truth("remount ro rc=%d" % rc)
    rc, o = sh("umount %s" % m)
    truth("umount %s rc=%d" % (m, rc))
    rc, o = sh("mount -t tmpfs none %s/does-not-exist" % D)
    truth("mount on missing dir rc=%d (%s)" % (rc, o[:60]))
    b = os.path.join(D, "bind")
    os.makedirs(b, exist_ok=True)
    rc, o = sh("mount --bind /etc %s && umount %s" % (b, b))
    truth("bind mount /etc rc=%d" % rc)


def w_sync():
    p = os.path.join(D, "sync.txt")
    fd = os.open(p, os.O_WRONLY | os.O_CREAT, 0o644)
    os.write(fd, b"a")
    os.fsync(fd)
    os.fdatasync(fd)
    libc.syncfs(fd)
    os.close(fd)
    os.sync()
    truth("fsync x1, fdatasync x1, syncfs x1, sync x1")


def w_tcp():
    port4, port6 = 47001, 47002
    payload = b"q" * 100000
    def serve(fam, addr, port, n):
        s = socket.socket(fam, socket.SOCK_STREAM)
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind((addr, port)); s.listen(16)
        for _ in range(n):
            c, _a = s.accept()
            got = 0
            while got < len(payload):
                b = c.recv(65536)
                if not b:
                    break
                got += len(b)
            c.sendall(b"r" * 50000)
            c.close()
        s.close()
    ts = [threading.Thread(target=serve, args=(socket.AF_INET, "127.0.0.1", port4, 3)),
          threading.Thread(target=serve, args=(socket.AF_INET6, "::1", port6, 3))]
    for t in ts:
        t.start()
    time.sleep(0.2)
    for fam, addr, port in [(socket.AF_INET, "127.0.0.1", port4), (socket.AF_INET6, "::1", port6)]:
        for i in range(3):
            c = socket.socket(fam, socket.SOCK_STREAM)
            c.connect((addr, port))
            c.sendall(payload)
            got = 0
            while True:
                b = c.recv(65536)
                if not b:
                    break
                got += len(b)
            c.close()
            truth("tcp %s:%d client sent 100000 B, received %d B" % (addr, port, got))
    for t in ts:
        t.join()
    c = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    try:
        c.connect(("127.0.0.1", 47009))
    except ConnectionRefusedError:
        truth("tcp connect 127.0.0.1:47009 refused")
    c.close()


def w_dns():
    for i in range(5):
        socket.getaddrinfo("localhost", 80)
    truth("getaddrinfo(localhost) x5 pid=%d" % os.getpid())
    for i in range(2):
        try:
            socket.gethostbyname("localhost")
        except Exception:
            pass
    truth("gethostbyname(localhost) x2")


def w_caps():
    p = os.path.join(D, "capfile")
    open(p, "w").close()
    os.chown(p, 1000, 1000)
    truth("chown as root x1 (CAP_CHOWN)")
    rc, o = sh("cat /etc/shadow > /dev/null")
    truth("cat /etc/shadow rc=%d" % rc)


def _loop(size_mb, name):
    img = os.path.join(D, name)
    sh("truncate -s %dM %s" % (size_mb, img))
    rc, dev = sh("losetup -f --show %s" % img)
    return dev


def w_bio():
    dev = os.environ.get("WL_LOOP") or _loop(256, "bio.img")
    rc, o = sh("dd if=/dev/zero of=%s bs=4k count=500 oflag=direct" % dev)
    truth("dd %s bs=4k count=500 oflag=direct rc=%d" % (dev, rc))
    rc, o = sh("dd if=/dev/zero of=%s bs=1M count=20 oflag=direct seek=10" % dev)
    truth("dd %s bs=1M count=20 oflag=direct rc=%d" % (dev, rc))
    rc, o = sh("dd if=%s of=/dev/null bs=64k count=200 iflag=direct" % dev)
    truth("dd read %s bs=64k count=200 iflag=direct rc=%d" % (dev, rc))
    p = os.path.join(D, "bio-file")
    rc, o = sh("dd if=/dev/zero of=%s bs=1M count=16 oflag=direct" % p)
    truth("dd root-fs file bs=1M count=16 oflag=direct rc=%d" % rc)


def w_file():
    p = os.path.join(D, "file-10m")
    with open(p, "wb") as f:
        for i in range(10):
            f.write(b"\0" * (1 << 20))
        f.flush(); os.fsync(f.fileno())
    truth("wrote 10 MiB to %s in 1 MiB writes, fsync" % p)
    with open(p, "rb") as f:
        while f.read(1 << 20):
            pass
    truth("read 10 MiB from %s in 1 MiB reads" % p)
    q = os.path.join(D, "small")
    for i in range(50):
        with open(q, "w") as f:
            f.write("s")
    truth("open+write+close small file x50")


def w_readahead():
    p = os.path.join(D, "ra-50m")
    if not os.path.exists(p):
        sh("dd if=/dev/zero of=%s bs=1M count=50" % p)
    sh("sync; echo 3 > /proc/sys/vm/drop_caches")
    with open(p, "rb") as f:
        while f.read(1 << 16):
            pass
    truth("cold sequential read of 50 MiB")


def w_sleep():
    for i in range(50):
        time.sleep(0.01)
    truth("nanosleep 10 ms x50 pid=%d" % os.getpid())
    for i in range(5):
        time.sleep(0.1)
    truth("nanosleep 100 ms x5")


def w_cpu():
    t = time.time()
    n = 0
    while time.time() - t < 1.5:
        n += 1
    truth("busy loop 1.5 s pid=%d" % os.getpid())


def w_futex():
    lock = threading.Lock()
    stop = time.time() + 1.5
    def worker():
        while time.time() < stop:
            with lock:
                time.sleep(0.001)
    ts = [threading.Thread(target=worker) for _ in range(4)]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    truth("4 threads contending one lock for 1.5 s pid=%d" % os.getpid())


def w_syscalls():
    for i in range(10000):
        os.getppid()
    truth("getppid x10000 pid=%d" % os.getpid())
    for i in range(1000):
        try:
            os.close(9999)
        except OSError:
            pass
    truth("close(9999) EBADF x1000")


def w_oom():
    rc, o = sh("systemd-run --quiet --wait --collect -p MemoryMax=64M -p MemorySwapMax=0 "
               "python3 -c 'a=[]\nwhile True: a.append(bytearray(8<<20))'")
    truth("OOM in a 64M scope rc=%d" % rc)


def w_md():
    a = _loop(64, "md-a.img"); b = _loop(64, "md-b.img")
    rc, o = sh("yes | mdadm --create /dev/md77 --level=1 --raid-devices=2 --metadata=1.2 --run %s %s" % (a, b))
    truth("mdadm create md77 rc=%d" % rc)
    rc, o = sh("dd if=/dev/zero of=/dev/md77 bs=4k count=10 oflag=direct conv=fsync")
    truth("dd md77 conv=fsync rc=%d" % rc)
    sh("mdadm --stop /dev/md77; losetup -d %s %s" % (a, b))


def w_tls():
    for u in ["https://github.com", "https://example.com"]:
        rc, o = sh("curl -s -o /dev/null -w '%%{http_code}' %s" % u)
        truth("curl %s -> %s rc=%d" % (u, o, rc))


def w_lifecycle():
    """Files with known lifetimes, a rename and an rmdir (filelife / filegone)."""
    def mk(name):
        p = os.path.join(D, name)
        with open(p, "w") as f:
            f.write("x" * 100)
        return p
    for name, secs in [("life-a-500ms", 0.5), ("life-b-1500ms", 1.5), ("life-c-0ms", 0)]:
        p = mk(name)
        time.sleep(secs)
        os.unlink(p)
        truth("DELETE %s after %.1f s (open O_CREAT, unlink)" % (name, secs))
    p = os.path.join(D, "life-d-mknod-300ms")
    os.mknod(p, 0o644 | 0o100000)  # S_IFREG: vfs_create()
    time.sleep(0.3)
    os.unlink(p)
    truth("DELETE life-d-mknod-300ms after 0.3 s (mknod S_IFREG, unlink)")
    p = mk("life-e-old")
    q = os.path.join(D, "life-e-new")
    os.rename(p, q)
    truth("RENAME life-e-old -> life-e-new")
    os.unlink(q)
    truth("DELETE life-e-new")
    dd = os.path.join(D, "life-f-dir")
    os.mkdir(dd)
    os.rmdir(dd)
    truth("RMDIR life-f-dir")
    try:
        os.unlink(os.path.join(D, "life-g-missing"))
    except FileNotFoundError:
        truth("failed unlink life-g-missing ENOENT (should not be reported)")


def w_mix():
    w_exec(); w_open(); w_stat(); w_sync(); w_sleep()


def w_leak():
    # child that leaks 200 x 4096 and 10 x 100000 and waits; prints pid
    src = os.path.join(D, "leaker.c")
    exe = os.path.join(D, "leaker")
    if not os.path.exists(exe):
        with open(src, "w") as f:
            f.write("""#include <stdlib.h>
#include <stdio.h>
#include <unistd.h>
#include <string.h>
int main(void){ sleep(3);
 for(int i=0;i<200;i++){ char*p=malloc(4096); memset(p,1,4096);}
 for(int i=0;i<10;i++){ char*p=calloc(1,100000); p[0]=1;}
 for(int i=0;i<100;i++){ char*p=malloc(777); free(p);}
 printf("leaked\\n"); fflush(stdout); sleep(6); return 0; }
""")
        sh("gcc -O0 -g -o %s %s" % (exe, src))
    p = subprocess.Popen([exe])
    with open(os.path.join(D, "leaker.pid"), "w") as f:
        f.write(str(p.pid))
    p.wait()
    truth("leaker pid=%d: 200 x 4096 B malloc + 10 x 100000 B calloc never freed, 100 x 777 B freed" % p.pid)


W = {k[2:]: v for k, v in globals().items() if k.startswith("w_")}

if __name__ == "__main__":
    for name in sys.argv[1:]:
        W[name]()
