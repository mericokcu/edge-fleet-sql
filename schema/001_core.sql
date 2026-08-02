-- Core schema: a fleet of edge devices running versioned models.
--
-- Deliberately no indexes here beyond what the constraints require. They live in
-- 002_indexes.sql so every query can be measured before and after they exist.

BEGIN;

DROP TABLE IF EXISTS inference_event, device_health, deployment, model_version, device CASCADE;
DROP TYPE IF EXISTS hardware_class, quantization;

CREATE TYPE hardware_class AS ENUM ('pi_zero', 'pi_4', 'jetson_nano', 'jetson_orin', 'x86_mini');
CREATE TYPE quantization AS ENUM ('fp32', 'fp16', 'int8');

CREATE TABLE device (
    device_id     integer PRIMARY KEY,
    hardware      hardware_class NOT NULL,
    cpu_cores     smallint       NOT NULL CHECK (cpu_cores > 0),
    ram_mb        integer        NOT NULL CHECK (ram_mb > 0),
    region        text           NOT NULL,
    registered_at timestamptz    NOT NULL
);

COMMENT ON TABLE device IS
    'One row per physical unit. Hardware is heterogeneous on purpose: the whole '
    'point of the fleet is that the same model behaves differently per device.';

CREATE TABLE model_version (
    model_version_id integer PRIMARY KEY,
    family           text         NOT NULL,
    semver           text         NOT NULL,
    quant            quantization NOT NULL,
    size_mb          numeric(8,2) NOT NULL CHECK (size_mb > 0),
    released_at      timestamptz  NOT NULL,
    UNIQUE (family, semver, quant)
);

-- Which model was on which device, and when. Temporal: retired_at IS NULL means
-- "still deployed". Queries that ask "what was running at time T" have to join
-- against this range rather than against the device's current model.
CREATE TABLE deployment (
    deployment_id    bigint      PRIMARY KEY,
    device_id        integer     NOT NULL REFERENCES device,
    model_version_id integer     NOT NULL REFERENCES model_version,
    deployed_at      timestamptz NOT NULL,
    retired_at       timestamptz,
    CHECK (retired_at IS NULL OR retired_at > deployed_at)
);

COMMENT ON COLUMN deployment.retired_at IS
    'NULL means currently deployed. Half-open interval [deployed_at, retired_at).';

-- The fact table. Everything interesting is a question about this.
CREATE TABLE inference_event (
    event_id         bigint      PRIMARY KEY,
    device_id        integer     NOT NULL REFERENCES device,
    model_version_id integer     NOT NULL REFERENCES model_version,
    occurred_at      timestamptz NOT NULL,
    latency_ms       numeric(8,2) NOT NULL CHECK (latency_ms >= 0),
    confidence       real        NOT NULL CHECK (confidence BETWEEN 0 AND 1),
    -- NULL where no ground truth ever arrived: most events are never labelled.
    was_correct      boolean,
    input_bytes      integer     NOT NULL CHECK (input_bytes > 0)
);

CREATE TABLE device_health (
    device_id   integer     NOT NULL REFERENCES device,
    sampled_at  timestamptz NOT NULL,
    cpu_pct     real        NOT NULL CHECK (cpu_pct BETWEEN 0 AND 100),
    mem_pct     real        NOT NULL CHECK (mem_pct BETWEEN 0 AND 100),
    temp_c      real        NOT NULL,
    battery_pct real        CHECK (battery_pct BETWEEN 0 AND 100),
    PRIMARY KEY (device_id, sampled_at)
);

COMMIT;
