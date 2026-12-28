# kmod #529: cost of the `__versions` lookup per module

Run: https://github.com/GuguguYun/oss-lab/actions/runs/52269927130 (workflow
`.github/workflows/kmod-review-1228.yml`, job `versions`), ubuntu-26.04 runner.

- Modules: Ubuntu 26.04 `linux-modules-7.0.0-56-generic` 7.0.0-56.56, 6900 modules,
  unpacked from the .deb into `<dir>/lib/modules/7.0.0-56-generic/`.
- Builds: master = kmod-project/kmod dfdaf66, hash only = GuguguYun/kmod 306cbf8
  (#529 as posted), this PR = b0549bd (scan below 32 entries, hash from 32).
- `scripts/kmod-review-1228/versions-bench.c`: per module, `kmod_module_get_dependency_symbols()`
  with the ELF already loaded; best of 7 batches of >= 200 us, 5 rounds alternating the builds,
  `taskset -c 1`. Instructions: one call per module under callgrind.
- `per-module.tsv`: module, entries, undefined symbols, Ir and ns per build.
- `depmod.md`: `depmod -b <dir> 7.0.0-56-generic`, 11 runs per build, alternating.
