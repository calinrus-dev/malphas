# Physics engines on the same scenes

One program builds 25 scenes on each engine through the seven calls of [backend.h](physics/backend.h) and prints a table. Seven rows time a step. The others measure an answer that is known: how far a box slides, what a chain stretches, what a collision leaves.

```sh
bash bench/physics/build.sh
bench/build/physics/scenes -r 3 bench/build/physics/{malphas,box3d,jolt,rapier,physx,mujoco}.so
```

`build.sh` fetches the engines at fixed revisions and needs CMake, a C++ compiler, Cargo for Rapier and Mojo for Malphas. `-t 8` gives every engine eight threads, `-e 8` the same number of substeps or iterations, and `-s` runs the rows whose name holds some words.

## Method

- All bodies start from the same numbers, step by 1/60 s, have no damping and never sleep. Friction 0.6 and restitution 0 unless the row says otherwise.
- Each engine keeps its own defaults for solver effort: Malphas 8 substeps, Box3D 4, Jolt 10 velocity and 2 position iterations, Rapier 4 iterations, PhysX 4 of its TGS solver. MuJoCo runs 8 substeps, as its default step is 2 ms.
- Every cell runs in a process of its own. A time is the best of three rounds, taken in turns.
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
| The same with 40 boxes, mm | 0 | falls | 434 | falls | 434 | falls | 23.7 |
| Balls at 200 m/s that cross a 2 cm wall, % | 0 | 0 | 0 | 0 | 0 | 0 | 100 |

All but MuJoCo, which did not end, give the same bits in the pit with one and eight threads. A ball rolls down a ramp at its exact speed on every engine.

Box3D is the fastest on most scenes, by 3.8 times on the pyramid and 1.9 in the pit, with half the substeps. Joints that close loops cost Malphas about five times as much as the other game engines. Jolt solves the packed block in 60 % of the time, with 15 times the drift. A column of 40 boxes falls in Malphas and stands in Box3D and Rapier.

## Limits

- One machine in the cloud and one operating system. Compare columns, not milliseconds with other machines.
- The adapters use the public interface of each engine as its documentation shows it. An expert in one of them may get more out of it.
- MuJoCo is made for robots. It keeps all contacts and joints in one system, which is exact and slow for a pile.
- No scene has meshes, vehicles or cloth.
