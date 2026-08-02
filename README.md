# edge-fleet-sql

A Postgres schema for a fleet of edge devices running versioned ML models, loaded with
five million synthetic inference events, and a growing set of questions asked against
it — each one committed with the query plan before and after the indexes that serve it.

The point is not the schema. It is the write-up next to each query: what was asked, what
the planner did, what changed, and where the change did not pay off.

## Running it

Needs Docker. Nothing is installed on the host and the container binds to **5433**, so a
locally installed Postgres on 5432 is left alone.

```bash
make up       # start postgres:16-alpine
make load     # schema + ~5M rows, about 2.5 minutes
make indexes  # add the indexes (separate step, on purpose)
make psql     # open a shell
make down     # stop and delete the volume
```

Volume is adjustable — `make load EVENTS=20000000 DEVICES=2000`.

Indexes are a **separate step** because the whole repo depends on being able to run a
query without them and then with them. Folding them into the DDL would make every
before/after comparison here impossible to reproduce.

## The data

Generated entirely in SQL, no Python and no download. Draws are hashed from each row's
id rather than taken from `random()`, so the dataset is byte-for-byte identical on every
machine — the busiest device carries exactly 273,468 events wherever you run it.

That makes **plan shapes, row counts and buffer counts** comparable across machines.
Wall-clock timings are not: on the same laptop the same plan varied by a factor of two
between runs depending on cache state. Each write-up quotes the run whose plan is
committed, and says so.

| table | rows | what it is |
|---|---:|---|
| `device` | 600 | heterogeneous hardware, Pi Zero through Jetson Orin |
| `model_version` | 36 | 3 families × 4 versions × fp32/fp16/int8 |
| `deployment` | 3,000 | temporal: `[deployed_at, retired_at)`, staggered rollouts |
| `inference_event` | 5,000,000 | the fact table |
| `device_health` | 576,200 | 15-minute telemetry samples |

Three properties are deliberate, because without them the queries have nothing to find:

- **Traffic is skewed.** A power curve over deployments means the busiest device carries
  273k events and the quietest a few hundred — as fleets actually behave.
- **Latency separates by hardware and quantisation.** fp32 on a Pi Zero is a different
  product from int8 on an Orin, and 1.5% of calls hit a long tail.
- **Rollouts are staggered** across ~400 distinct moments. If every device flipped at
  once, "the window around each device's own change" would collapse into one global
  window and the temporal join would prove nothing.

## Queries

| # | question | rows read, before → after | plan change |
|---|---|---|---|
| [001](queries/001-tail-latency-by-hardware.md) | Which hardware misses its latency budget this week? | 5,000,000 → 224,358 | Seq Scan → Bitmap Index Scan |
| [002](queries/002-latency-around-model-rollout.md) | Did the current model make each device slower? | 5,000,000 → 296 × 600 loops | Seq Scan → Nested Loop of index scans |

Both write-ups spend more space on what the numbers mean than on the speedup.

001 cuts rows read by a factor of twenty and **barely changes the buffer count**, because
4.5% of rows scattered across 180 days still touches nearly every page — and it loses
parallelism on the way. 002 gets substantially faster while touching **four times as many
buffers**, which is worth understanding before anyone tunes by buffer count.

## Adding the next one

One query per sitting. Each is self-contained, so a gap of a fortnight costs nothing.

1. `make reset` for a clean database without indexes.
2. Write `queries/NNN-slug.sql` — the question in a comment, then
   `EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)` over it.
3. `make plan-before Q=NNN-slug`, save to `queries/plans/NNN-before.txt`.
4. Add whatever index the plan argues for to `schema/002_indexes.sql`, with a comment
   saying which query needs it.
5. `make plan-after Q=NNN-slug`, save to `queries/plans/NNN-after.txt`.
6. Write `queries/NNN-slug.md`: the answer, the two plans, and what actually changed.
   **If the index did not help, say so and keep the query** — that is the more useful
   entry.
7. Add a row to the table above.

### Questions waiting to be asked

- Which devices report health telemetry but have stopped serving inferences?
- Confidence versus correctness on the labelled sample — is the model calibrated, and
  does calibration drift per quantisation?
- Same model family, fp32 against int8, on identical hardware: what does the accuracy
  actually cost in latency?
- Devices whose events straddle a deployment boundary — how much traffic is attributed
  to a model that had already been retired?
- Battery and thermals against the latency tail: does the p99 track temperature?
