# 002 — Latency either side of each device's own rollout

**Question.** When a device moved to the model it runs today, did it get slower?

Rollouts are staggered across roughly 400 distinct moments, so "before and after" is a
different wall-clock window for every device. The comparison has to anchor to each
device's own `deployed_at`, which is what makes this a temporal join rather than a date
filter.

## Answer

| hardware | devices | p95 before | p95 after | n before | n after |
|---|---:|---:|---:|---:|---:|
| pi_zero | 150 | 517.06 | **196.64** | 19,162 | 23,437 |
| pi_4 | 225 | 172.61 | **65.53** | 30,204 | 36,240 |
| jetson_nano | 75 | 104.66 | **39.79** | 11,834 | 13,395 |
| x86_mini | 75 | 73.93 | **28.14** | 10,333 | 12,128 |
| jetson_orin | 75 | 27.14 | **10.29** | 9,382 | 11,514 |

The rollout cut p95 by roughly two thirds everywhere — consistent with the current
generation being more aggressively quantised. The effect is uniform across hardware,
which is the useful part: it means the win came from the model, not from a handful of
fast devices dragging an average around.

Classes are only reported with at least 200 events on both sides. A p95 built from a
dozen calls is noise, and shipping it as a regression would be worse than saying
nothing.

## Plan, before and after the index

| | before | after |
|---|---|---|
| access | Parallel Seq Scan, 2 workers | Nested Loop, 600 × Index Scan |
| rows read from the fact table | 5,000,000 | 296 per device, 600 loops |
| buffers | 42,420 hit | 180,140 hit |
| execution (this run) | 1462 ms | 520 ms |

Full output: [`plans/002-before.txt`](plans/002-before.txt) ·
[`plans/002-after.txt`](plans/002-after.txt)

## The counter-intuitive bit

**The faster plan touches four times as many buffers.** 180,140 against 42,420, and it
still finishes in roughly a third of the time.

Buffer count is not a proxy for speed. The nested loop runs 600 index scans and each
heap fetch lands on a different page, so pages get visited repeatedly — but they are
all cache hits, and the loop only ever handles the ~177k rows that fall inside a
rollout window. The sequential plan read fewer distinct pages, then paid to filter and
join five million rows it did not want.

Cheap repeated access to hot pages beats expensive single-pass work over everything.
Anyone tuning by buffer count alone would have picked the wrong plan here.

## On the timings

The figures above come from one run, after warming the cache with two throwaway
executions. **Repeated runs varied widely** — the sequential version was measured
anywhere between 810 ms and 1460 ms for an identical plan. Treat the milliseconds as
direction, not benchmark.

Stable across runs and machines: the plan shape, the row counts, the buffer counts.
Those follow from the fixed dataset, and they are the numbers worth arguing about.

The partial index on `deployment` matters more than its 32 kB suggests: it turns the
"currently deployed" lookup into a 600-row index scan that feeds the loop, instead of a
scan over 3,000 rows of which 80% are retired.

## Follow-ups worth measuring

- Push the ±3 day window into a lateral join and see whether the planner keeps the
  nested loop as the fleet grows.
- At what device count does the nested loop lose to a hash join? 600 devices is small;
  the answer probably changes at 50,000.
