#!/usr/bin/env python3
"""Create a logrotate test tree for one scenario.

usage: logrotate-gen.py <scenario> <n> <root>

Writes <root>/logs/... (the log files and their old rotations),
<root>/main.conf and <root>/state.  Every log holds one line so that
"ifempty" does not matter.
"""
import datetime
import os
import sys

STANZA_OPTS = "    daily\n    ifempty\n    nocompress\n    missingok\n"


def touch(path, data=b"x\n", mtime=None):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    if data:
        os.write(fd, data)
    os.close(fd)
    if mtime is not None:
        os.utime(path, (mtime, mtime))


def state_line(path, when):
    return '"%s" %d-%d-%d-%d:%d:%d\n' % (path, when.year, when.month, when.day,
                                         when.hour, when.minute, when.second)


def main():
    scenario, n, root = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    logs = os.path.join(root, "logs")
    os.makedirs(logs)
    names = ["app%07d.log" % i for i in range(n)]
    now = datetime.datetime.now()
    state = ["logrotate state -- version 2\n"]
    conf = []

    if scenario == "state" or scenario == "state-expired":
        # a huge state file, but only one configured log
        touch(os.path.join(logs, "one.log"))
        when = now - datetime.timedelta(days=2 if scenario == "state" else 400)
        state += [state_line(os.path.join(root, "gone", name), when) for name in names]
        conf.append('"%s/one.log" {\n%s    rotate 7\n}\n' % (logs, STANZA_OPTS))
    elif scenario == "snippets":
        d = os.path.join(root, "conf.d")
        os.makedirs(d)
        for name in names:
            touch(os.path.join(logs, name))
            with open(os.path.join(d, name[:-4]), "w") as f:
                f.write('"%s/%s" {\n%s    rotate 7\n}\n' % (logs, name, STANZA_OPTS))
        conf.append("include %s\n" % d)
    else:
        extra = "    rotate 7\n"
        olddir = logs
        # dateext: the rotation count is reached, so every rotation also
        # removes the oldest rotated log
        if scenario in ("dateext", "olddir"):
            extra = "    rotate 3\n    dateext\n"
        if scenario == "delaycompress":
            # compress with cat, so the run is not dominated by gzip
            extra = ("    rotate 2\n    dateext\n    compress\n    delaycompress\n"
                     "    compresscmd /bin/cat\n    compressext .gz\n")
        if scenario == "olddir":
            extra += "    olddir old\n"
            olddir = os.path.join(logs, "old")
            os.makedirs(olddir)
        if scenario == "unlimited":
            extra = "    rotate -1\n"
        if scenario == "shared":
            extra += ("    sharedscripts\n    prerotate\n        true\n    endscript\n"
                      "    postrotate\n        true\n    endscript\n")
        old_dates = [(now - datetime.timedelta(days=d)).strftime("-%Y%m%d") for d in (3, 4, 5)]
        for name in names:
            touch(os.path.join(logs, name))
            if scenario in ("dateext", "olddir"):
                for suffix in old_dates:
                    touch(os.path.join(olddir, name + suffix))
            elif scenario == "delaycompress":
                # two compressed rotations and the previous, still uncompressed one
                touch(os.path.join(logs, name + old_dates[2] + ".gz"))
                touch(os.path.join(logs, name + old_dates[1] + ".gz"))
                touch(os.path.join(logs, name + old_dates[0]))
            elif scenario == "unlimited":
                for idx in (1, 2):
                    touch(os.path.join(logs, "%s.%d" % (name, idx)))
        if scenario == "nonforce":
            # a regular cron run: every log was last rotated two days ago
            when = now - datetime.timedelta(days=2)
            state += [state_line(os.path.join(logs, name), when) for name in names]
        conf.append('"%s/*.log" {\n%s%s}\n' % (logs, STANZA_OPTS, extra))

    with open(os.path.join(root, "main.conf"), "w") as f:
        f.writelines(conf)
    with open(os.path.join(root, "state"), "w") as f:
        f.writelines(state)


if __name__ == "__main__":
    main()
