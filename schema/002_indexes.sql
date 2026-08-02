-- Indexes live apart from the DDL on purpose: every query in queries/ is measured
-- once without them and once with them, and the plans are committed side by side.
-- Adding these in 001_core.sql would make that comparison impossible to show.
--
-- Each index below exists because a specific query needed it. None were added
-- speculatively — an index nobody's plan uses is write amplification and disk.

BEGIN;

-- 001: "the last N days across the fleet". The predicate is on occurred_at alone
-- and selects a few percent of the table, which is where a btree beats a scan.
--
-- BRIN would be tempting for a time column and a tenth of the size, but it only
-- pays when physical row order tracks the column. Here events are generated in
-- id order while occurred_at is scattered across 180 days, so the correlation is
-- near zero and BRIN would degrade to reading everything.
CREATE INDEX IF NOT EXISTS inference_event_occurred_at_idx
    ON inference_event (occurred_at);

-- 002: "a window around each device's own rollout". The join is per device and
-- then bounded by time, so device_id has to lead; occurred_at second turns the
-- range into a contiguous read within each device's slice.
CREATE INDEX IF NOT EXISTS inference_event_device_occurred_idx
    ON inference_event (device_id, occurred_at);

-- 002: the "currently deployed" lookup. Partial, because rows with retired_at set
-- are 80% of the table and no query in this repo asks for them by device alone.
CREATE INDEX IF NOT EXISTS deployment_live_device_idx
    ON deployment (device_id)
    WHERE retired_at IS NULL;

COMMIT;

ANALYZE inference_event;
ANALYZE deployment;
