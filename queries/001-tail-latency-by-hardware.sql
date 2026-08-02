-- 001 — Which hardware classes are blowing the latency budget this week?
--
-- Averages hide this completely: a Pi Zero that answers in 400 ms most of the
-- time but occasionally takes 4 s is a worse product than one that always takes
-- 700 ms. So the question is about the tail, not the mean, and it is scoped to
-- the last 7 days because "is it bad right now" is the thing anyone acts on.

EXPLAIN (ANALYZE, BUFFERS, COSTS OFF)
SELECT
    d.hardware,
    count(*)                                                          AS events,
    round(avg(e.latency_ms), 1)                                       AS mean_ms,
    percentile_disc(0.50) WITHIN GROUP (ORDER BY e.latency_ms)        AS p50_ms,
    percentile_disc(0.95) WITHIN GROUP (ORDER BY e.latency_ms)        AS p95_ms,
    percentile_disc(0.99) WITHIN GROUP (ORDER BY e.latency_ms)        AS p99_ms
FROM inference_event e
JOIN device d USING (device_id)
WHERE e.occurred_at >= now() - interval '7 days'
GROUP BY d.hardware
ORDER BY p99_ms DESC;
