# 001 — Tail latency by hardware class

**Question.** Which hardware classes are missing their latency budget this week?

## Answer

| hardware | events | mean | p50 | p95 | p99 |
|---|---:|---:|---:|---:|---:|
| pi_zero | 53,923 | 178.0 | 160.06 | 196.69 | **1130.02** |
| pi_4 | 83,928 | 59.4 | 53.50 | 65.60 | 376.01 |
| jetson_nano | 31,211 | 35.9 | 32.38 | 39.80 | 216.68 |
| x86_mini | 28,296 | 25.1 | 22.82 | 28.07 | 146.40 |
| jetson_orin | 27,007 | 9.3 | 8.40 | 10.30 | 56.37 |

The mean is useless here. A Pi Zero answers in 160 ms half the time, but one call in a
hundred takes **1.13 s — seven times its own median**. Every class shows the same shape,
so the tail is not a hardware defect; it is the small fraction of calls that hit
throttling or contention. A budget written against the mean would call this fleet
healthy.

## Plan, before and after the index

| | before | after |
|---|---|---|
| access | Parallel Seq Scan, 2 workers | Bitmap Index Scan → Bitmap Heap Scan |
| rows read from the fact table | 5,000,000 | 224,358 |
| buffers | 42,340 hit | 42,668 hit |
| execution (this run) | 456 ms | 343 ms |

Full output: [`plans/001-before.txt`](plans/001-before.txt) ·
[`plans/001-after.txt`](plans/001-after.txt)

## What changed

The index turns a filter into a lookup. The sequential plan reads all five million rows
and throws away 95% of them; the bitmap plan reads the 224 thousand that fall inside the
window and nothing else.

Two details are worth noticing.

**Buffer count barely moved** — 42,340 against 42,668 — even though the row count fell
by a factor of twenty. The bitmap heap scan still visits most of the table's pages,
because 4.5% of rows scattered at random across 180 days means almost every page holds
at least one match. The saving is in rows processed, not pages touched.

**The indexed plan gave up parallelism.** The sequential version ran across two workers;
the bitmap version runs on one. Some of what the index won back was spent here, and it
is why the gain is a fraction rather than the twenty-fold the row counts suggest.

At 4.5% selectivity this table is near the crossover. Narrow the window to a day and the
index wins comfortably; widen it to a month and the planner goes back to scanning —
correctly.

## On the timings

The execution times above come from one run, after warming the cache with two
throwaway executions. **Repeated runs on the same machine varied between roughly 260 ms
and 460 ms for the same plan**, depending on cache state and what else the laptop was
doing. Treat the millisecond figures as indicative of direction, not as a benchmark.

What *is* stable across runs and machines: the plan shape, the row counts, and the
buffer counts. Those come from the fixed dataset and are the numbers worth arguing
about.

## Follow-ups worth measuring

- Does `(occurred_at) INCLUDE (latency_ms, device_id)` let this go index-only and skip
  the heap visit that currently costs most of the buffers?
- Would an hourly rollup make the percentile cheap enough that the question stops
  needing the fact table at all?
