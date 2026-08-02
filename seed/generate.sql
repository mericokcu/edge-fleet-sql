-- Synthetic fleet data, generated entirely in SQL. No Python, no external dataset.
--
-- Volume is the point. On a few hundred rows every plan is a sequential scan and
-- there is nothing to say about indexes; the defaults here produce a few million
-- inference events so the planner has to make real choices.
--
-- Override on the command line:  psql -v events=20000000 -f seed/generate.sql

\set ON_ERROR_STOP on
\if :{?events}
\else
  \set events 5000000
\endif
\if :{?devices}
\else
  \set devices 600
\endif

\echo 'Generating' :events 'inference events across' :devices 'devices...'

BEGIN;

-- Fixed seed: the same volume produces the same rows on every machine, so the
-- query plans in queries/*.md are reproducible rather than anecdotal.
SELECT setseed(0.42);

TRUNCATE inference_event, device_health, deployment, model_version, device RESTART IDENTITY CASCADE;

-- ---------------------------------------------------------------- devices ----
-- Hardware is skewed towards the cheap end, the way a real fleet is: lots of
-- Pis, a handful of Orins.
INSERT INTO device (device_id, hardware, cpu_cores, ram_mb, region, registered_at)
SELECT
    g,
    hw,
    CASE hw WHEN 'pi_zero' THEN 1 WHEN 'pi_4' THEN 4 WHEN 'jetson_nano' THEN 4
            WHEN 'jetson_orin' THEN 8 ELSE 4 END,
    CASE hw WHEN 'pi_zero' THEN 512 WHEN 'pi_4' THEN 4096 WHEN 'jetson_nano' THEN 4096
            WHEN 'jetson_orin' THEN 16384 ELSE 8192 END,
    (ARRAY['eu-west','eu-central','tr-ist','us-east','ap-south'])[1 + (g * 7) % 5],
    now() - (interval '1 day' * (200 + (g % 160)))
FROM generate_series(1, :devices) g
CROSS JOIN LATERAL (
    SELECT (ARRAY['pi_zero','pi_zero','pi_4','pi_4','pi_4','jetson_nano','jetson_orin','x86_mini'])[1 + (g * 13) % 8]::hardware_class AS hw
) h;

-- ---------------------------------------------------------- model versions ----
INSERT INTO model_version (model_version_id, family, semver, quant, size_mb, released_at)
SELECT
    row_number() OVER (ORDER BY fam, minor, q),
    fam,
    '1.' || minor || '.0',
    q::quantization,
    round((base_mb * CASE q WHEN 'fp32' THEN 1.0 WHEN 'fp16' THEN 0.52 ELSE 0.28 END)::numeric, 2),
    now() - (interval '1 day' * (180 - minor * 30))
FROM (VALUES ('detector', 92.0), ('classifier', 44.0), ('keyword', 12.5)) AS f(fam, base_mb)
CROSS JOIN generate_series(0, 3) AS m(minor)
CROSS JOIN unnest(ARRAY['fp32','fp16','int8']) AS qq(q);

-- ------------------------------------------------------------ deployments ----
-- Each device runs a chain of 5 back-to-back deployments over the last 180 days.
-- The last one is still live (retired_at IS NULL), which is what makes the
-- temporal queries non-trivial.
--
-- Each device carries a fixed offset of up to ~16 days, so rollouts are staggered
-- the way a real fleet updates rather than every device flipping at the same
-- instant. Without it, "the window around each device's own model change"
-- collapses into one global window and the temporal join proves nothing.
INSERT INTO deployment (deployment_id, device_id, model_version_id, deployed_at, retired_at)
SELECT
    (d.device_id - 1) * 5 + s AS deployment_id,
    d.device_id,
    1 + ((d.device_id * 3 + s * 7) % (SELECT count(*) FROM model_version))::int,
    now() - (interval '1 day' * (180 - (s - 1) * 36)) + rollout_offset,
    CASE WHEN s = 5 THEN NULL
         ELSE now() - (interval '1 day' * (180 - s * 36)) + rollout_offset END
FROM device d
CROSS JOIN generate_series(1, 5) s
CROSS JOIN LATERAL (SELECT interval '1 hour' * (d.device_id % 400) AS rollout_offset) o;

-- Denormalised helper so the big insert joins one narrow table instead of four.
CREATE TEMP TABLE dep_ctx AS
SELECT
    dp.deployment_id,
    dp.device_id,
    dp.model_version_id,
    dp.deployed_at,
    COALESCE(dp.retired_at, now()) AS ends_at,
    -- Latency floor by hardware, discounted by quantisation. int8 on an Orin is
    -- fast; fp32 on a Pi Zero is where the tail lives.
    (CASE dv.hardware WHEN 'pi_zero' THEN 420 WHEN 'pi_4' THEN 140
                      WHEN 'jetson_nano' THEN 85 WHEN 'jetson_orin' THEN 22
                      ELSE 60 END
     * CASE mv.quant WHEN 'fp32' THEN 1.0 WHEN 'fp16' THEN 0.62 ELSE 0.38 END
    )::numeric AS latency_base
FROM deployment dp
JOIN device dv USING (device_id)
JOIN model_version mv USING (model_version_id);

CREATE INDEX ON dep_ctx (deployment_id);
ANALYZE dep_ctx;

-- A uniform value in [0,1) derived from an event id and a stream number, so each
-- event can draw several independent-looking numbers without calling random().
-- IMMUTABLE and pure: same input, same output, on any machine.
CREATE OR REPLACE FUNCTION hash_unit(seed bigint, stream int)
RETURNS double precision AS $$
    SELECT (hashint8(seed * 8 + stream) & 2147483647)::double precision / 2147483648.0;
$$ LANGUAGE sql IMMUTABLE;

-- -------------------------------------------------------- inference events ----
-- Deployment choice is skewed (power curve) so a minority of devices carry most
-- of the traffic — otherwise every per-device aggregate looks identical and the
-- queries have nothing to find.
INSERT INTO inference_event
    (event_id, device_id, model_version_id, occurred_at, latency_ms, confidence, was_correct, input_bytes)
-- Each event's draws are hashed from its own id rather than taken from random().
-- Two reasons. random() in a join predicate is re-evaluated per scanned row, so a
-- single event matches several deployments and duplicates the primary key; and a
-- LATERAL that never mentions the outer row is uncorrelated, so the planner
-- evaluates it once and every one of the five million events comes out identical.
-- Hashing the id sidesteps both, and makes the dataset byte-for-byte reproducible.
SELECT
    g,
    c.device_id,
    c.model_version_id,
    c.deployed_at + (c.ends_at - c.deployed_at) * p.r_time,
    round((
        c.latency_base * (0.75 + p.r_lat * 0.5)
        -- 1.5% of calls hit a long tail: thermal throttling, GC, contention.
        + CASE WHEN p.r_spike < 0.015 THEN c.latency_base * (3 + p.r_lat * 9) ELSE 0 END
    )::numeric, 2),
    (0.55 + p.r_conf * 0.45)::real,
    -- Ground truth arrives for a small labelled sample only.
    CASE WHEN p.r_lab < 0.08 THEN p.r_corr > 0.12 ELSE NULL END,
    900 + (p.r_bytes * 62000)::int
FROM generate_series(1, :events) g
CROSS JOIN (SELECT count(*)::int AS n FROM dep_ctx) nd
CROSS JOIN LATERAL (
    SELECT
        1 + floor(power(hash_unit(g, 1), 2.2) * nd.n)::int AS did,
        hash_unit(g, 2) AS r_time,
        hash_unit(g, 3) AS r_lat,
        hash_unit(g, 4) AS r_spike,
        hash_unit(g, 5) AS r_conf,
        hash_unit(g, 6) AS r_lab,
        hash_unit(g, 7) AS r_corr,
        hash_unit(g, 8) AS r_bytes
) p
JOIN dep_ctx c ON c.deployment_id = p.did;

-- ----------------------------------------------------------- device health ----
-- 15-minute samples for the last 30 days, first 200 devices only.
INSERT INTO device_health (device_id, sampled_at, cpu_pct, mem_pct, temp_c, battery_pct)
SELECT
    d.device_id,
    now() - (interval '15 minutes' * s),
    (18 + random() * 78)::real,
    (30 + random() * 65)::real,
    (34 + random() * 38)::real,
    CASE WHEN d.hardware IN ('pi_zero','pi_4') THEN (random() * 100)::real ELSE NULL END
FROM device d
CROSS JOIN generate_series(0, 30 * 96) s
WHERE d.device_id <= 200;

DROP FUNCTION hash_unit(bigint, int);

COMMIT;

-- Stats matter as much as indexes: without ANALYZE the "before" plans would be
-- bad for reasons that have nothing to do with the indexes under discussion.
ANALYZE device;
ANALYZE model_version;
ANALYZE deployment;
ANALYZE inference_event;
ANALYZE device_health;

\echo ''
\echo 'Row counts:'
SELECT 'device' AS table, count(*) FROM device
UNION ALL SELECT 'model_version', count(*) FROM model_version
UNION ALL SELECT 'deployment',    count(*) FROM deployment
UNION ALL SELECT 'inference_event', count(*) FROM inference_event
UNION ALL SELECT 'device_health',  count(*) FROM device_health;
