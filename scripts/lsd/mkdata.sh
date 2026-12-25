#!/bin/bash
# Build the directories the lsd measurements list.
#   flat10k  10,000 empty regular files (the lsr / #378 benchmark shape)
#   mixed    3,000 entries: files of several sizes, executables, dirs, symlinks, a dangling symlink
#   tree     a copy of /usr/include (a real, nested tree) for --tree and -R
set -euo pipefail
root=${1:-/tmp/lsd-data}
rm -rf "$root"; mkdir -p "$root/flat10k" "$root/mixed"
( cd "$root/flat10k" && seq 1 10000 | xargs touch )
( cd "$root/mixed"
  for i in $(seq 1 1500); do printf '%*s' $((i * 37 % 9000)) x > "file$i.txt"; done
  for i in $(seq 1 300); do printf '#!/bin/sh\n' > "run$i.sh"; chmod +x "run$i.sh"; done
  for i in $(seq 1 600); do mkdir "dir$i"; done
  for i in $(seq 1 599); do ln -s "file$i.txt" "link$i"; done
  ln -s does-not-exist dangling
  # a few entries with a POSIX ACL, so the "+" marker of the long listing is exercised
  if command -v setfacl >/dev/null; then setfacl -m u:nobody:r file1.txt file2.txt run1.sh; setfacl -m u:nobody:rx dir1; fi )
cp -a /usr/include "$root/tree"
for d in flat10k mixed tree; do echo "$d: $(find "$root/$d" | wc -l) entries"; done
