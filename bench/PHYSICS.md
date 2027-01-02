# Physics engines on the same scenes

One program builds 34 scenes on each engine through the seven calls of [backend.h](physics/backend.h) and prints a table. Eight rows time a step. The others measure an answer that is known: how far a box slides, what a chain stretches, what a collision leaves.

```sh
bash bench/physics/build.sh
bench/build/physics/scenes -r 3 bench/build/physics/{malphas,box3d,jolt,rapier,physx,mujoco}.so
```

`build.sh` fetches the engines at fixed revisions and needs CMake, a C++ compiler, Cargo for Rapier and Mojo for Malphas. `-t 8` gives every engine eight threads, `-e 8` the same number of substeps or iterations, `-s` runs the rows whose name holds some words, and `-c` counts the processor time of all threads instead of the time that passes.

## Method

- All bodies start from the same numbers, step by 1/60 s, have no damping and never sleep. Friction 0.6 and restitution 0 unless the row says otherwise.
- Each engine keeps its own defaults for solver effort: Malphas 8 substeps, Box3D 4, Jolt 10 velocity and 2 position iterations, Rapier 4 iterations, PhysX 4 of its TGS solver. MuJoCo runs 8 substeps, as its default step is 2 ms.
- Every cell runs in a process of its own. A time is the best of three rounds, taken in turns. Every other round runs the engines in reverse, since the first one finds the processor cooler. The two tables of engines were recorded before that.
- Built with `-O3` or the release build of the engine for `x86-64-v3`.

## Results

Recorded on 23 December 2026 with Malphas at `6bee228`, Box3D at `804557e`, Jolt 5.7.0, Rapier 0.36.1, PhysX 5.9.1 and MuJoCo 4.2.0. One thread of an Intel Xeon at 2.2 GHz on Google Colab, Linux x86-64. A dash is a row that did not end within 60 s.

| | Exact | Malphas | Box3D | Jolt | Rapier | PhysX | MuJoCo |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Block of 1000 boxes, ms | | 15.2 | 14.2 | 9.35 | 23.2 | 19.3 | - |
| Pyramid of 465 boxes, ms | | 3.12 | 0.81 | 2.91 | 1.86 | 1.97 | 130 |
| Pile of 4096 balls, ms | | 23.4 | 16.0 | 31.0 | 35.3 | 20.3 | - |
| 2000 mixed bodies in a pit, ms | | 12.4 | 6.69 | 17.2 | 14.7 | 14.3 | - |
| Their worst step as they fall in, ms | | 14.6 | 13.2 | 25.9 | 24.7 | 16.7 | - |
| Net of 870 balls and 1711 joints, ms | | 11.0 | 2.28 | 1.72 | 2.34 | 2.24 | 270 |
| 4096 boxes that touch nothing, ms | | 1.29 | 1.28 | 2.00 | 3.09 | 1.76 | 29.4 |
| Drift of the block in 5 s, mm | 0 | 6.4 | 16.0 | 93.6 | 48.1 | 18.0 | - |
| Drift of the pyramid in 5 s, mm | 0 | 15.6 | 62.7 | 249 | 60.7 | 73.6 | 9.1 |
| Worst joint of the net after 5 s, mm | 0 | 2.3 | 0.9 | 127 | 4.5 | 3.8 | - |
| Box at 10 m/s, mu 0.5, stops after, m | 10.19 | 10.2 | 10.2 | 10.1 | 10.2 | 10.1 | 10.2 |
| Creep of a box on a 25 degree ramp in 10 s, mm | 0 | 0 | 0.003 | 0.001 | 0.017 | 0 | 41.4 |
| Rebound of a drop of 2 m, e 0.8, m | 1.28 | 1.280 | 1.249 | 1.282 | 1.249 | 1.243 | - |
| Last ball of a row hit at 5 m/s, e 1, m/s | 5 | 5.00 | 1.70 | 1.66 | 2.08 | 2.05 | - |
| Energy of 27 elastic boxes after 5 s | 1 | 0.998 | 0.402 | 0.912 | 2.33 | 0.028 | - |
| Angular momentum lost by a flipping plate in 20 s, % | 0 | 0.012 | 21.8 | 15.7 | 3.57 | 5.93 | 16.4 |
| Sink of a top at 200 rad/s in 10 s, mm | 0 | 0.17 | 283 | 296 | 282 | 88.2 | 134 |
| Sink of 100 kg on 1 kg, mm | 0 | 8.7 | 34.9 | 31.8 | 34.9 | 24.4 | 2.4 |
| Stretch of 10 links with 100 times their weight, mm | 0 | 0.5 | 155 | 290 | 127 | 306 | 388 |
| The same with 1000 times, mm | 0 | 96.2 | 580 | 5072 | 452 | 5275 | 3948 |
| Drift of a column of 20 boxes in 20 s, mm | 0 | 26.6 | 106 | falls | 106 | falls | 7.8 |
| The same with 40 boxes, mm | 0 | 108 | 434 | falls | 434 | falls | 23.7 |
| Balls at 200 m/s that cross a 2 cm wall, % | 0 | 0 | 0 | 0 | 0 | 0 | 100 |

All but MuJoCo, which did not end, give the same bits in the pit with one and eight threads. A ball rolls down a ramp at its exact speed on every engine.

Box3D is the fastest on most scenes, by 3.8 times on the pyramid and 1.9 in the pit, with half the substeps. Joints that close loops cost Malphas about five times as much as the other game engines. Jolt solves the packed block in 60 % of the time, with 15 times the drift. A column of 40 boxes stands in Malphas, Box3D and Rapier. That cell of Malphas is newer than the rest: it was measured on 28 December 2026 on an AMD EPYC 7B12, on `7eb03818` with the contacts of [#634](https://github.com/calinrus-dev/malphas/issues/634). Without them the column fell after 16.3 s.

## Results on an i7-12700H

Recorded on 26 December 2026 with Malphas at `dcb7fe74` and the same revisions of Box3D, Jolt and Rapier. PhysX and MuJoCo were not built there. Laptop on AC power, Linux 7.4.0-3-cachyos, `Mojo 1.3.0`, GCC 16.2.1. A time is the best of six rounds, taken in turns.

The processor mixes P-cores and E-cores, and Linux started the unpinned process on an E-core, where the pyramid takes 3.03 ms instead of 1.06 ms. The single thread is therefore pinned to a P-core, and the eight threads share the twelve hardware threads of the six P-cores.

| | Malphas 1T | Box3D 1T | Jolt 1T | Rapier 1T | Malphas 8T | Box3D 8T | Jolt 8T | Rapier 8T |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Block of 1000 boxes, ms | 2.877 | 5.110 | 3.802 | 6.569 | 1.217 | 3.729 | 1.459 | 2.039 |
| Pyramid of 465 boxes, ms | 1.059 | 0.369 | 1.229 | 0.759 | 0.564 | 0.209 | 0.697 | 0.638 |
| Pile of 4096 balls, ms | 6.572 | 5.211 | 11.9 | 11.6 | 3.780 | 1.638 | 4.161 | 3.796 |
| 2000 mixed bodies in a pit, ms | 3.778 | 2.248 | 6.969 | 4.498 | 2.141 | 0.899 | 2.954 | 1.490 |
| Their worst step as they fall in, ms | 4.207 | 5.204 | 9.945 | 8.943 | 2.935 | 2.320 | 4.521 | 4.529 |
| Net of 870 balls and 1711 joints, ms | 0.771 | 0.996 | 0.841 | 1.051 | 0.872 | 0.395 | 0.576 | 0.489 |
| 4096 boxes that touch nothing, ms | 0.550 | 0.499 | 1.064 | 1.495 | 0.319 | 0.182 | 0.689 | 1.636 |

With one thread Malphas is the fastest of the four on the block, the net and the worst step of the pit. Box3D is 2.9 times faster on the pyramid, 1.7 in the pit, 1.3 on the pile and 1.1 on the free boxes, and Rapier also beats Malphas on the pyramid. With eight threads Malphas leads only on the block and is the slowest on the net.

At this revision the net takes as long with eight threads as with one, because one thread solved the joints that close loops. Threads share them since [#757](https://github.com/calinrus-dev/malphas/issues/757) (measured on the i7-12700H over 20 paired rounds: `0.751 ms` at 1T, `0.452 ms` at 4T, `0.481 ms` at 8T, `0.509 ms` at 16T, `0.029 mm` worst joint after 5 s; `2000 Pit` 8T `2.662 -> 2.135 ms`, `Pyramid` 8T `0.560 -> 0.468 ms`, `Block` 8T `1.115 -> 1.036 ms`; uneven 40-body columns `173.7 / 53.4 / 190.9 mm`, bit-identical 1T == 8T across pit, net, block, pyramid, and 40-box column), and the table rows of the net in this file predate that change. Before #757, measured alone, one and eight threads both take 0.77 ms, except in one of 16 launches with eight threads, 0.921 ms. The table has 0.872 ms for eight threads, and another run of the same sequence gave 1.006 ms. After half a minute of load the processor reaches its power limit, and the clock of the P-cores falls from about 3.3 to 2.6 GHz. Under that load the best of eight rounds is 0.853 ms with one thread and 0.862 ms with eight. At `b4a43936` the row had 1.107 ms, because the joints of the net also woke threads that had nothing to solve. [#533](https://github.com/calinrus-dev/malphas/pull/533) fixed that.

Re-measured after pinning Stolas to `f238c7d` and counting strip imbalance in `count_loop_jobs` (10 rounds, i7-12700H): `0.763 ms` at 1T, `0.478 ms` wall / `1.863 ms` CPU at 4T, `0.491 ms` wall / `2.546 ms` CPU at 8T, and `0.529 ms` wall / `3.390 ms` CPU at 16T (still `1.000` bit-identical 1T == 8T across pit, net, block, pyramid, and 40-box column). The extra CPU time at 8T and 16T is consistent with physics dispatching at `grain_size=0`, since `stolas_jobs.c` only caps woken workers when `grain_size > 0` (at least in part alongside spin-waiting within the phase).

The accuracy rows of the other three engines repeat the table above, except for the energy of the elastic boxes in Jolt, 0.897. In Malphas the worst joint of the net is now off by 0.028 mm, the chain stretches by less than 0.001 mm with 100 and with 1000 times its weight, and the top sinks 0.29 mm. The column of 40 boxes fell at this revision, with a drift of 12,311 mm against 434 mm in Box3D and Rapier. With the contacts of #634 it drifts 108.4 mm, and less than 0.001 mm of that sideways. The pit gives the same bits with one and eight threads.

```sh
bash bench/physics/build.sh malphas box3d jolt rapier
cd bench/build/physics
taskset -c 4 ./scenes -r 6 -s ms ./malphas.so ./box3d.so ./jolt.so ./rapier.so
taskset -c 0-11 ./scenes -t 8 -r 6 -s ms ./malphas.so ./box3d.so ./jolt.so ./rapier.so
```

## Results of v0.11.0 on the i7-12700H

Recorded on 2 January 2027 with Malphas at `a7b8ba3f` (`v0.11.0`) on the laptop of the last section. Only Malphas was rebuilt for this run. A time is the best of three rounds (`-r 3`), taken in turns.

The one-thread run is pinned with `taskset -c 0` to P-core 0 (4.6 GHz max). The eight-thread run was made without `taskset`, so Linux could place its threads on P-cores and E-cores. Part of any difference between the two tables can come from that placement.

One thread, pinned to P-core 0:

| | Exact | Malphas | Box3D | Jolt | Rapier |
| --- | ---: | ---: | ---: | ---: | ---: |
| Block of 1000 boxes, ms |  | 2.898 | 5.862 | 3.959 | 7.738 |
| Pyramid of 465 boxes, ms |  | 1.051 | 0.361 | 1.222 | 0.775 |
| Pile of 4096 balls, ms |  | 7.156 | 6.290 | 13.2 | 14.0 |
| 2000 mixed bodies in a pit, ms |  | 3.887 | 2.421 | 7.001 | 4.994 |
| Their worst step as they fall in, ms |  | 4.240 | 5.595 | 9.439 | 9.931 |
| Net of 870 balls and 1711 joints, ms |  | 0.755 | 0.985 | 0.849 | 1.031 |
| Heap of 100 chains of 6 capsules, ms |  | 4.895 | 0.570 | 0.936 | 1.097 |
| 4096 boxes that touch nothing, ms |  | 0.549 | 0.490 | 1.053 | 1.469 |
| Drift of the block in 5 s, mm | 0 | 6.384 | 16.0 | 93.6 | 48.1 |
| Drift of the pyramid in 5 s, mm | 0 | 15.6 | 62.7 | 249.4 | 60.7 |
| Worst joint of the net after 5 s, mm | 0 | 0.029 | 0.908 | 127.2 | 4.471 |
| Same bits in the pit with 1 and 8 threads | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Same bits in the net with 1 and 8 threads | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Same bits in the block with 1 and 8 threads | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Same bits in the pyramid with 1 and 8 threads | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Same bits in a column of 40 boxes with 1 and 8 threads | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Box at 10 m/s, mu 0.5, stops after, m | 10.19 | 10.2 | 10.2 | 10.1 | 10.2 |
| Creep of a box on a 25 degree ramp in 10 s, mm | 0 | 0.000 | 0.003 | 0.001 | 0.017 |
| Ball that rolls down a ramp, share of its speed | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Rebound of a drop of 2 m, e 0.8, m | 1.28 | 1.280 | 1.249 | 1.282 | 1.249 |
| Last ball of a row hit at 5 m/s, e 1, m/s | 5 | 5.000 | 1.704 | 1.664 | 2.083 |
| Energy of 27 elastic boxes after 5 s | 1 | 0.997 | 0.402 | 0.897 | 2.331 |
| Angular momentum lost by a flipping plate in 20 s, % | 0 | 0.012 | 21.8 | 15.7 | 3.569 |
| Sink of a top at 200 rad/s in 10 s, mm | 0 | 0.291 | 283.1 | 295.7 | 282.3 |
| Sink of 100 kg on 1 kg, mm | 0 | 8.714 | 34.9 | 31.8 | 34.9 |
| Stretch of 10 links with 100 times their weight, mm | 0 | 0.000 | 155.2 | 289.9 | 127.2 |
| The same with 1000 times, mm | 0 | 0.000 | 579.8 | 5072 | 451.5 |
| Drift of a column of 20 boxes in 20 s, mm | 0 | 26.6 | 106.4 | 14110 | 106.4 |
| The same with 40 boxes, mm | 0 | 108.4 | 433.6 | 19636 | 433.8 |
| With 40 slabs of 0.8 x 0.2 x 0.5 m, mm | 0 | 173.7 | 694.7 | 8544 | 694.9 |
| With 40 pillars of 0.4 x 0.8 x 0.3 m, mm | 0 | 53.4 | 216.2 | 31514 | 224.2 |
| With 40 boxes of 5 kg and 1 kg in turn, mm | 0 | 190.9 | 948.8 | 20215 | 1708 |
| Balls at 200 m/s that cross a 2 cm wall, % | 0 | 0.000 | 0.000 | 0.000 | 0.000 |

With one thread Malphas is the fastest of the four on three of the eight timed rows: the block (2.898 ms, Jolt 3.959), the worst step of the pit (4.240 ms, Box3D 5.595) and the net (0.755 ms, Jolt 0.849). Box3D is the fastest on the other five: 2.9 times faster than Malphas on the pyramid, 1.6 in the pit, 1.1 on the pile and on the free boxes, and 8.6 on the heap of chains, where Malphas is the slowest of the four. Rapier also beats Malphas on the pyramid.

Eight threads (`-t 8`), not pinned:

| | Exact | Malphas | Box3D | Jolt | Rapier |
| --- | ---: | ---: | ---: | ---: | ---: |
| Block of 1000 boxes, ms |  | 1.092 | 3.901 | 1.489 | 2.336 |
| Pyramid of 465 boxes, ms |  | 0.546 | 0.233 | 0.713 | 0.674 |
| Pile of 4096 balls, ms |  | 3.299 | 1.847 | 4.995 | 5.434 |
| 2000 mixed bodies in a pit, ms |  | 2.145 | 1.135 | 3.409 | 1.915 |
| Their worst step as they fall in, ms |  | 2.820 | 2.781 | 4.248 | 6.036 |
| Net of 870 balls and 1711 joints, ms |  | 1.091 | 0.490 | 0.659 | 0.710 |
| Heap of 100 chains of 6 capsules, ms |  | 11.9 | 0.393 | 0.349 | 0.979 |
| 4096 boxes that touch nothing, ms |  | 0.221 | 0.188 | 0.634 | 1.558 |
| Drift of the block in 5 s, mm | 0 | 6.384 | 16.0 | 93.6 | 48.1 |
| Drift of the pyramid in 5 s, mm | 0 | 15.6 | 62.7 | 249.4 | 60.7 |
| Worst joint of the net after 5 s, mm | 0 | 0.029 | 0.908 | 127.2 | 4.471 |
| Same bits in the pit with 1 and 8 threads | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Same bits in the net with 1 and 8 threads | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Same bits in the block with 1 and 8 threads | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Same bits in the pyramid with 1 and 8 threads | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Same bits in a column of 40 boxes with 1 and 8 threads | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Box at 10 m/s, mu 0.5, stops after, m | 10.19 | 10.2 | 10.2 | 10.1 | 10.2 |
| Creep of a box on a 25 degree ramp in 10 s, mm | 0 | 0.000 | 0.003 | 0.001 | 0.017 |
| Ball that rolls down a ramp, share of its speed | 1 | 1.000 | 1.000 | 1.000 | 1.000 |
| Rebound of a drop of 2 m, e 0.8, m | 1.28 | 1.280 | 1.249 | 1.282 | 1.249 |
| Last ball of a row hit at 5 m/s, e 1, m/s | 5 | 5.000 | 1.704 | 1.664 | 2.083 |
| Energy of 27 elastic boxes after 5 s | 1 | 0.997 | 0.402 | 0.897 | 2.331 |
| Angular momentum lost by a flipping plate in 20 s, % | 0 | 0.012 | 21.8 | 15.7 | 3.569 |
| Sink of a top at 200 rad/s in 10 s, mm | 0 | 0.291 | 283.1 | 295.7 | 282.3 |
| Sink of 100 kg on 1 kg, mm | 0 | 8.714 | 34.9 | 31.8 | 34.9 |
| Stretch of 10 links with 100 times their weight, mm | 0 | 0.000 | 155.2 | 289.9 | 127.2 |
| The same with 1000 times, mm | 0 | 0.000 | 579.8 | 5072 | 451.5 |
| Drift of a column of 20 boxes in 20 s, mm | 0 | 26.6 | 106.4 | 14110 | 106.4 |
| The same with 40 boxes, mm | 0 | 108.4 | 433.6 | 19636 | 433.8 |
| With 40 slabs of 0.8 x 0.2 x 0.5 m, mm | 0 | 173.7 | 694.7 | 8544 | 694.9 |
| With 40 pillars of 0.4 x 0.8 x 0.3 m, mm | 0 | 53.4 | 216.2 | 31514 | 224.2 |
| With 40 boxes of 5 kg and 1 kg in turn, mm | 0 | 190.9 | 948.8 | 20215 | 1708 |
| Balls at 200 m/s that cross a 2 cm wall, % | 0 | 0.000 | 0.000 | 0.000 | 0.000 |

With eight threads Malphas is the fastest of the four on the block only. Box3D is faster on the other seven timed rows, and Malphas is the slowest on the net and on the heap of chains. The heap goes from 4.895 ms with one thread on the P-core to 11.9 ms with eight, where Jolt takes 0.349 ms and Box3D 0.393. On 28 December 2026 the same row took 4.739 ms with eight threads pinned to the P-cores (see the next section). The 11.9 ms match a process that starts on an E-core, where one thread takes 12.2 ms: at that revision one thread solved the whole heap. [Joint trees in contact](#joint-trees-in-contact) has the row after [#817](https://github.com/calinrus-dev/malphas/issues/817). The pit, the net, the block, the pyramid and the column of 40 boxes give the same bits with one and eight threads, and that column drifts 108.4 mm.

```sh
bash bench/physics/build.sh malphas
cd bench/build/physics
taskset -c 0 ./scenes -r 3 ./malphas.so ./box3d.so ./jolt.so ./rapier.so
./scenes -t 8 -r 3 ./malphas.so ./box3d.so ./jolt.so ./rapier.so
```

## Processor time of the threads

A thread that waits for the next loop of a step spins. It costs the renderer, the audio and the battery as much as one that works, and `-c` counts it: the processor time of all threads per step. Each cell has Malphas at `0ae0a1c9`, whose threads stayed for the whole step, and the commit that added this section. Recorded on 28 December 2026 on the i7-12700H, pinned as in [its first section](#results-on-an-i7-12700h), the best of ten rounds (four with one thread) on a warm machine. The sixteen threads, the number the Player takes there, run on all twenty hardware threads.

| | 1 thread | 8 threads | Processor time of 8 | 16 threads | Processor time of 16 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Block of 1000 boxes, ms | 2.869 / 2.979 | 1.200 / 1.261 | 10.4 / 10.5 | 1.518 / 1.386 | 25.8 / 13.0 |
| Pyramid of 465 boxes, ms | 1.096 / 1.057 | 0.585 / 0.574 | 4.659 / 4.282 | 0.815 / 0.691 | 12.1 / 8.113 |
| Pile of 4096 balls, ms | 6.953 / 6.898 | 3.691 / 3.590 | 30.5 / 29.8 | 3.576 / 3.607 | 57.6 / 56.7 |
| 2000 mixed bodies in a pit, ms | 3.849 / 3.875 | 2.075 / 1.979 | 16.5 / 16.1 | 2.140 / 2.184 | 32.9 / 23.6 |
| Their worst step as they fall in, ms | 5.461 / 4.958 | 2.369 / 2.282 | 23.2 / 23.1 | 2.792 / 2.841 | 47.4 / 32.6 |
| Net of 870 balls and 1711 joints, ms | 0.767 / 0.765 | 0.761 / 0.759 | 0.767 / 0.769 | 0.769 / 0.763 | 0.768 / 0.768 |
| Heap of 100 chains of 6 capsules, ms | 4.736 / 4.736 | 5.623 / 4.739 | 41.9 / 6.944 | 6.336 / 4.976 | 106.7 / 8.808 |
| 4096 boxes that touch nothing, ms | 0.550 / 0.548 | 0.228 / 0.218 | 1.853 / 1.729 | 0.248 / 0.237 | 3.050 / 3.727 |

The solver now keeps only the threads that find something to do. In the heap of chains, whose joints and contacts were work for one thread at this revision, the others used to spin next to it and slowed it down. With sixteen threads the block, the pyramid and the pit keep seven or eight, or eleven, and lose nothing. With eight threads most of their processor time goes into waiting for each other at the end of 160 or more short loops per step, which has not changed. The net runs on one thread before and after.

Before the sorting or the coloring of a very large step the threads leave too. A pile of 27,000 balls, which is not among the scenes, went from 37.3 to 32.7 ms with eight threads and from 297 to 207 ms of processor time. Below about 800 us of work for one thread they stay; at the measured revision the job pool woke all of its threads at once.

```sh
bash bench/physics/build.sh malphas
cd bench/build/physics
taskset -c 4 ./scenes -r 4 -s ms ./malphas.so
taskset -c 0-11 ./scenes -t 8 -r 10 -s ms ./malphas.so
taskset -c 0-11 ./scenes -t 8 -r 10 -s ms -c ./malphas.so
./scenes -t 16 -r 10 -s ms ./malphas.so
./scenes -t 16 -r 10 -s ms -c ./malphas.so
```

## Joint trees in contact

Threads share the joint trees that touch since [#817](https://github.com/calinrus-dev/malphas/issues/817). Each cell has Malphas at `f79b7104` and the commit that added this section. Recorded on 2 January 2027 on the i7-12700H, the best of five rounds taken in turns, with one thread on `taskset -c 0` and eight on `taskset -c 0-11`. A second copy of the first library ran in the same rounds as a control, and the last two columns have it.

| | 1 thread | 8 threads | Control, 1 thread | Control, 8 threads |
| --- | ---: | ---: | ---: | ---: |
| Block of 1000 boxes, ms | 2.872 / 2.855 | 1.037 / 1.082 | 2.875 | 1.074 |
| Pyramid of 465 boxes, ms | 1.060 / 1.047 | 0.489 / 0.480 | 1.058 | 0.489 |
| Pile of 4096 balls, ms | 6.764 / 6.839 | 3.349 / 3.323 | 6.787 | 3.328 |
| 2000 mixed bodies in a pit, ms | 3.906 / 3.874 | 2.242 / 2.276 | 3.877 | 2.259 |
| Their worst step as they fall in, ms | 4.270 / 4.208 | 2.544 / 2.611 | 4.270 | 2.578 |
| Net of 870 balls and 1711 joints, ms | 0.754 / 0.760 | 0.514 / 0.536 | 0.755 | 0.542 |
| Heap of 100 chains of 6 capsules, ms | 4.835 / 5.117 | 4.785 / 1.404 | 4.834 | 4.893 |
| 4096 boxes that touch nothing, ms | 0.549 / 0.551 | 0.221 / 0.223 | 0.548 | 0.221 |

With eight threads the heap takes 3.4 times less than before and 3.6 times less than with one. The processor time of all threads goes from 6.925 to 11.2 ms, because the helpers stay and wait for each other between colors. In ten launches without `taskset` the median goes from 11.9 to 1.880 ms and the worst from 11.9 to 2.007 ms.

With one thread the heap takes 5.8 % longer. A build that visits the trees in the order of the bank instead of by color took 4.896 ms next to 4.835 and 5.084 ms in the same rounds, so most of the difference comes with the new order. Whether that is the cache or the other way in which the chains fall was not measured. Box3D, Jolt and Rapier still take a fraction of that time (see [v0.11.0](#results-of-v0110-on-the-i7-12700h)).

The heap of chains gives the same bits with one and eight threads, and so do the other five scenes with that row. Every accuracy row prints the same number as before.

```sh
bash bench/physics/build.sh malphas  # Once per revision: keep the first library as base.so and copy it to base2.so
cd bench/build/physics
taskset -c 0 ./scenes -r 5 -s ms ./base.so ./malphas.so ./base2.so
taskset -c 0-11 ./scenes -t 8 -r 5 -s ms ./base.so ./malphas.so ./base2.so
taskset -c 0-11 ./scenes -t 8 -c -r 3 -s Heap ./base.so ./malphas.so
for i in $(seq 10); do ./scenes -t 8 -r 1 -s "6 capsules, ms" ./base.so ./malphas.so; done
```

## Limits

- Two machines and one operating system. Compare columns, not milliseconds with other machines.
- The adapters use the public interface of each engine as its documentation shows it. An expert in one of them may get more out of it.
- MuJoCo is made for robots. It keeps all contacts and joints in one system, which is exact and slow for a pile.
- No scene has meshes, vehicles or cloth.
