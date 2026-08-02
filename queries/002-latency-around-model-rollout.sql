-- 002 — Did the current model make each device slower than the one it replaced?
--
-- Rollouts are staggered, so "before and after" is a different wall-clock window
-- for every device. That is the point: the comparison has to be anchored to each
-- device's own deployed_at, which means joining the fact table against a temporal
-- range rather than a fixed date filter.
--
-- Devices with fewer than 200 events on either side are dropped — a p95 computed
-- from a handful of calls is noise, and reporting it as a regression would be
-- worse than reporting nothing.

EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
WITH live AS (
    -- The deployment currently in force on each device.
    SELECT device_id, model_version_id, deployed_at
    FROM deployment
    WHERE retired_at IS NULL
),
windowed AS (
    SELECT
        l.device_id,
        e.latency_ms,
        e.occurred_at < l.deployed_at AS is_before
    FROM live l
    JOIN inference_event e
      ON e.device_id = l.device_id
     AND e.occurred_at >= l.deployed_at - interval '3 days'
     AND e.occurred_at <  l.deployed_at + interval '3 days'
)
SELECT
    d.hardware,
    count(DISTINCT w.device_id)                                                   AS devices,
    percentile_disc(0.95) WITHIN GROUP (ORDER BY w.latency_ms)
        FILTER (WHERE w.is_before)                                                AS p95_before,
    percentile_disc(0.95) WITHIN GROUP (ORDER BY w.latency_ms)
        FILTER (WHERE NOT w.is_before)                                            AS p95_after,
    count(*) FILTER (WHERE w.is_before)                                           AS n_before,
    count(*) FILTER (WHERE NOT w.is_before)                                       AS n_after
FROM windowed w
JOIN device d USING (device_id)
GROUP BY d.hardware
HAVING count(*) FILTER (WHERE w.is_before) >= 200
   AND count(*) FILTER (WHERE NOT w.is_before) >= 200
ORDER BY p95_after DESC;
