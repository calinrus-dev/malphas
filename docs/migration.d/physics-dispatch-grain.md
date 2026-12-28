## physics: `dispatch_jobs` is called with a grain of 0

`physics_step` and `physics_step_fixed` call `dispatch_jobs` once or a few times per step for 16 items with a grain of 0, as `par_each_slab` does: every thread runs one share of the items. They used to ask once per step for the threads they wanted, with a grain of 1. Only a host with a dispatch function of its own has to act. The job pool of Malphas needs no change.

Before:

```mojo
for i in range(0, items, grain):
    start_job(function, context, i, min(i + grain, items), worker=0)
```

After:

```mojo
threads = min(threads, items)
for worker in range(threads):
    start_job(function, context, items * worker // threads, items * (worker + 1) // threads, worker)
```

The call whose non-empty share holds item 0 leads and the others wait for its loops, so a host without threads must make that call first. `worker` identifies each thread in `0..threads-1` without gaps, and a step sends those with the highest numbers back first.
