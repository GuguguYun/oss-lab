### index_calculate_size() in index_write()

good: Ubuntu 26.04 7.0.0-56-generic modules, 11 native runs per variant; chain: 5000 fake modules, 3 runs
command: `depmod -b <root> <kver>`, pinned to one CPU

#### good

| variant | index | calls | Ir (callgrind) | µs, median (min-max) | instructions (perf) | cycles (perf) | depmod exit |
|---|---|---|---|---|---|---|---|
| master (no check) | modules.dep.bin | 11 | 1085613 | 955.9 (571.1-1174.6) | n/a | n/a | 0 |
|  | modules.alias.bin | 11 | 4110495 | 3694.5 (3597.9-3877.4) | n/a | n/a |  |
|  | modules.symbols.bin | 11 | 2284150 | 1222.8 (1124.9-1921.0) | n/a | n/a |  |
|  | modules.builtin.bin | 11 | 38093 | 11.8 (11.5-12.3) | n/a | n/a |  |
|  | modules.builtin.alias.bin | 11 | 192601 | 64.3 (63.0-64.9) | n/a | n/a |  |
| PR as posted: 64-bit total, check at the end | modules.dep.bin | 11 | 1116018 | 611.4 (523.3-976.1) | n/a | n/a | 0 |
|  | modules.alias.bin | 11 | 4258563 | 4052.5 (3592.2-4481.0) | n/a | n/a |  |
|  | modules.symbols.bin | 11 | 2361461 | 1309.0 (1192.2-1754.5) | n/a | n/a |  |
|  | modules.builtin.bin | 11 | 39434 | 12.0 (11.8-16.8) | n/a | n/a |  |
|  | modules.builtin.alias.bin | 11 | 199747 | 65.6 (64.5-66.6) | n/a | n/a |  |
| early return | modules.dep.bin | 11 | 1196031 | 1012.3 (557.7-1122.0) | n/a | n/a | 0 |
|  | modules.alias.bin | 11 | 4671793 | 4060.7 (3804.2-4577.5) | n/a | n/a |  |
|  | modules.symbols.bin | 11 | 2572680 | 1241.7 (1209.2-1411.6) | n/a | n/a |  |
|  | modules.builtin.bin | 11 | 42944 | 12.0 (11.6-12.4) | n/a | n/a |  |
|  | modules.builtin.alias.bin | 11 | 219300 | 65.7 (65.1-66.4) | n/a | n/a |  |


#### chain

| variant | index | calls | Ir (callgrind) | µs, median (min-max) | instructions (perf) | cycles (perf) | depmod exit |
|---|---|---|---|---|---|---|---|
| master (no check) | modules.dep.bin | 3 | 25351760 | 13693.2 (13210.4-14056.0) | n/a | n/a | 0 |
|  | modules.alias.bin | 3 | 411316 | 63.9 (55.0-177.9) | n/a | n/a |  |
|  | modules.symbols.bin | 3 | 522048 | 102.2 (96.7-118.3) | n/a | n/a |  |
| PR as posted: 64-bit total, check at the end | modules.dep.bin | 3 | 25370270 | 13710.3 (13117.0-13829.3) | n/a | n/a | 1 |
| early return | modules.dep.bin | 3 | 24617258 | 13406.1 (13079.4-13412.0) | n/a | n/a | 1 |

