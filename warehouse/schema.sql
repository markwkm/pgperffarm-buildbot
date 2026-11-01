-- Data warehouse for the test results that the Buildbot master records.
-- Apply this file once to an empty database, then load it with
-- tools/etl.sh.

-- ETL STATE

CREATE SCHEMA etl;

-- The highest Buildbot build ID at or below which every build has been
-- loaded.  Builds above it may still be running, so each load reads
-- the finished builds above it again and skips those already loaded.
CREATE TABLE etl.state (
    id boolean PRIMARY KEY DEFAULT true CHECK (id),
    last_buildid bigint NOT NULL
);

INSERT INTO etl.state (last_buildid) VALUES (0);

-- STAGING

-- Each load empties these tables and fills them with rows copied from
-- the Buildbot database without changes.

CREATE SCHEMA staging;

CREATE TABLE staging.build (
    buildid bigint PRIMARY KEY,
    buildername text NOT NULL,
    workername text NOT NULL,
    started_at timestamptz NOT NULL,
    complete_at timestamptz NOT NULL,
    results bigint,
    -- Whether the build's source stamp carries a patch, as try builds
    -- do.
    sourcestamp_patched boolean NOT NULL
);

CREATE TABLE staging.build_property (
    buildid bigint NOT NULL,
    name text NOT NULL,
    value jsonb,
    source text,
    PRIMARY KEY (buildid, name)
);

-- The lines of the logs of the steps that the transformations parse.
-- The stream is the first character of each line that Buildbot
-- stores: "o" for output, "e" for errors, and "h" for headers.
CREATE TABLE staging.log_line (
    buildid bigint NOT NULL,
    step text NOT NULL,
    log text NOT NULL,
    line bigint NOT NULL,
    stream char(1) NOT NULL,
    text text NOT NULL
);

-- The properties of each staged build that the warehouse uses, one row
-- per build.
CREATE VIEW staging.build_attribute AS
WITH property AS (
    SELECT buildid
         , max(value #>> '{}') FILTER (WHERE name = 'branch') AS branch
         , max(value #>> '{}') FILTER (WHERE name = 'revision')
               AS revision
         , max(value #>> '{}') FILTER (WHERE name = 'got_revision')
               AS got_revision
         , max(value #>> '{}') FILTER (WHERE name = 'scheduler')
               AS scheduler
         , coalesce(
               bool_or(value #>> '{}' <> '')
                   FILTER (WHERE name = 'postgresql.patch')
             , false
           ) AS postgresql_patch
         , coalesce(
               bool_or(value #>> '{}' <> '')
                   FILTER (WHERE name = 'dbt.patch')
             , false
           ) AS dbt_patch
         , coalesce(
               bool_or(value #>> '{}' <> '')
                   FILTER (WHERE name = 'custom_postgresql.conf')
             , false
           ) AS custom_conf
    FROM staging.build_property
    GROUP BY buildid
)
SELECT build.buildid
     , substring(build.buildername FROM '^[^-]+') AS test
     , build.buildername
     , build.workername
     , build.started_at
     , build.complete_at
     , build.results
     , nullif(property.branch, '') AS branch
     -- Forced builds may name no revision, and then build the branch
     -- head that the source step records in got_revision.
     , coalesce(
           nullif(property.revision, '')
         , nullif(property.got_revision, '')
       ) AS sha
     -- The scheduler names are the ones that master.cfg creates.
     , CASE
           WHEN property.scheduler = 'all' THEN 'poller'
           WHEN property.scheduler = 'try' THEN 'try'
           WHEN property.scheduler LIKE 'run-%' THEN 'force'
           ELSE 'other'
       END AS trigger
     -- Try builds apply their patch to PostgreSQL.
     , coalesce(property.postgresql_patch, false)
           OR build.sourcestamp_patched AS postgresql_patched
     , coalesce(property.dbt_patch, false) AS dbt_patched
     , coalesce(property.custom_conf, false) AS custom_conf
FROM staging.build
     LEFT OUTER JOIN property
       ON property.buildid = build.buildid;

-- DIMENSIONS

CREATE TABLE dim_date (
    date_key bigint PRIMARY KEY,
    date date NOT NULL UNIQUE,
    year smallint NOT NULL,
    quarter smallint NOT NULL,
    month smallint NOT NULL,
    day smallint NOT NULL,
    iso_year smallint NOT NULL,
    iso_week smallint NOT NULL,
    -- ISO 8601 numbering: 1 is Monday and 7 is Sunday.
    iso_day_of_week smallint NOT NULL
);

COMMENT ON COLUMN dim_date.date_key IS
    'The date as a number in the form YYYYMMDD.';

-- The workers that run the tests.
CREATE TABLE dim_plant (
    plant_key bigserial PRIMARY KEY,
    name text NOT NULL UNIQUE
);

CREATE TABLE dim_branch (
    branch_key bigserial PRIMARY KEY,
    name text NOT NULL UNIQUE
);

-- The times stay empty until a load finds the commit in the PostgreSQL
-- git clone.
CREATE TABLE dim_commit (
    commit_key bigserial PRIMARY KEY,
    sha text NOT NULL UNIQUE,
    committed_at timestamptz,
    authored_at timestamptz
);

-- Buildbot's result codes.
CREATE TABLE dim_result (
    result_key smallint PRIMARY KEY,
    name text NOT NULL UNIQUE
);

INSERT INTO dim_result (result_key, name)
VALUES (0, 'success')
     , (1, 'warnings')
     , (2, 'failure')
     , (3, 'skipped')
     , (4, 'exception')
     , (5, 'retry')
     , (6, 'cancelled');

-- How a build was started and what it changed from a plain build of
-- the commit.
CREATE TABLE dim_build_kind (
    build_kind_key bigserial PRIMARY KEY,
    trigger text NOT NULL
        CHECK (trigger IN ('poller', 'force', 'try', 'other')),
    postgresql_patched boolean NOT NULL,
    dbt_patched boolean NOT NULL,
    custom_conf boolean NOT NULL,
    UNIQUE (trigger, postgresql_patched, dbt_patched, custom_conf)
);

-- The parameters that the DBT-2 test step prints before it runs.
CREATE TABLE dim_dbt2_config (
    dbt2_config_key bigserial PRIMARY KEY,
    warehouses bigint,
    duration_seconds bigint,
    terminals_per_warehouse bigint,
    database_connections bigint,
    terminal_processes bigint,
    warehouses_per_driver bigint,
    UNIQUE NULLS NOT DISTINCT (
        warehouses
      , duration_seconds
      , terminals_per_warehouse
      , database_connections
      , terminal_processes
      , warehouses_per_driver
    )
);

CREATE TABLE dim_dbt2_transaction (
    dbt2_transaction_key bigserial PRIMARY KEY,
    name text NOT NULL UNIQUE
);

-- The parameters of a DBT-5 test.  The summary gives the number of
-- customers, and the test step prints the number of users that it
-- starts.  Only forced builds record the number of initial trade days,
-- as a build property, so it is empty for the other builds.
CREATE TABLE dim_dbt5_config (
    dbt5_config_key bigserial PRIMARY KEY,
    customers bigint,
    users bigint,
    initial_trade_days bigint,
    UNIQUE NULLS NOT DISTINCT (customers, users, initial_trade_days)
);

CREATE TABLE dim_dbt5_transaction (
    dbt5_transaction_key bigserial PRIMARY KEY,
    name text NOT NULL UNIQUE
);

-- FACTS

-- One row per finished build of any test.
CREATE TABLE fact_build (
    build_id bigint PRIMARY KEY,
    test text NOT NULL,
    builder text NOT NULL,
    plant_key bigint NOT NULL REFERENCES dim_plant,
    branch_key bigint REFERENCES dim_branch,
    commit_key bigint REFERENCES dim_commit,
    build_kind_key bigint NOT NULL REFERENCES dim_build_kind,
    result_key smallint REFERENCES dim_result,
    started_date_key bigint NOT NULL REFERENCES dim_date,
    completed_date_key bigint NOT NULL REFERENCES dim_date,
    started_at timestamptz NOT NULL,
    completed_at timestamptz NOT NULL,
    elapsed_seconds bigint NOT NULL
);

COMMENT ON COLUMN fact_build.build_id IS 'The Buildbot build ID.';

-- One row per DBT-2 build with a summary.
CREATE TABLE fact_dbt2_result (
    build_id bigint PRIMARY KEY REFERENCES fact_build,
    plant_key bigint NOT NULL REFERENCES dim_plant,
    branch_key bigint REFERENCES dim_branch,
    commit_key bigint REFERENCES dim_commit,
    build_kind_key bigint NOT NULL REFERENCES dim_build_kind,
    dbt2_config_key bigint REFERENCES dim_dbt2_config,
    completed_date_key bigint NOT NULL REFERENCES dim_date,
    notpm double precision NOT NULL,
    duration_minutes double precision,
    unknown_errors bigint,
    ramp_up_minutes double precision
);

COMMENT ON COLUMN fact_dbt2_result.notpm IS
    'New-order transactions per minute.';

-- One row per transaction type in each DBT-2 summary.
CREATE TABLE fact_dbt2_transaction (
    build_id bigint NOT NULL REFERENCES fact_dbt2_result,
    dbt2_transaction_key bigint NOT NULL REFERENCES dim_dbt2_transaction,
    plant_key bigint NOT NULL REFERENCES dim_plant,
    branch_key bigint REFERENCES dim_branch,
    commit_key bigint REFERENCES dim_commit,
    build_kind_key bigint NOT NULL REFERENCES dim_build_kind,
    dbt2_config_key bigint REFERENCES dim_dbt2_config,
    completed_date_key bigint NOT NULL REFERENCES dim_date,
    mix_percent double precision NOT NULL,
    response_time_average_seconds double precision NOT NULL,
    response_time_90th_seconds double precision NOT NULL,
    transactions bigint NOT NULL,
    rollbacks bigint NOT NULL,
    rollback_percent double precision NOT NULL,
    PRIMARY KEY (build_id, dbt2_transaction_key)
);

-- One row per DBT-5 build with a summary.
CREATE TABLE fact_dbt5_result (
    build_id bigint PRIMARY KEY REFERENCES fact_build,
    plant_key bigint NOT NULL REFERENCES dim_plant,
    branch_key bigint REFERENCES dim_branch,
    commit_key bigint REFERENCES dim_commit,
    build_kind_key bigint NOT NULL REFERENCES dim_build_kind,
    dbt5_config_key bigint REFERENCES dim_dbt5_config,
    completed_date_key bigint NOT NULL REFERENCES dim_date,
    trtps double precision NOT NULL,
    ramp_up_minutes double precision,
    measurement_interval_minutes double precision,
    transactions bigint
);

COMMENT ON COLUMN fact_dbt5_result.trtps IS
    'Trade Result transactions per second.';
COMMENT ON COLUMN fact_dbt5_result.transactions IS
    'Transactions completed in the measurement interval.';

-- One row per transaction type in each DBT-5 summary, which reports
-- the response times and the transaction mix in two tables.  The
-- summary prints N/A, stored here as an empty value, for the 90th
-- percentile response time and the share of the mix of the Data
-- Maintenance transaction.
CREATE TABLE fact_dbt5_transaction (
    build_id bigint NOT NULL REFERENCES fact_dbt5_result,
    dbt5_transaction_key bigint NOT NULL REFERENCES dim_dbt5_transaction,
    plant_key bigint NOT NULL REFERENCES dim_plant,
    branch_key bigint REFERENCES dim_branch,
    commit_key bigint REFERENCES dim_commit,
    build_kind_key bigint NOT NULL REFERENCES dim_build_kind,
    dbt5_config_key bigint REFERENCES dim_dbt5_config,
    completed_date_key bigint NOT NULL REFERENCES dim_date,
    response_time_minimum_seconds double precision,
    response_time_average_seconds double precision,
    response_time_90th_seconds double precision,
    response_time_maximum_seconds double precision,
    transactions bigint,
    mix_percent double precision,
    rollbacks bigint,
    warnings bigint,
    invalid bigint,
    PRIMARY KEY (build_id, dbt5_transaction_key)
);

-- REPORTS

-- The latest successful unpatched DBT-2 result for each plant, branch,
-- commit, and number of warehouses, which is what
-- tools/report-dbt2.sh plots.
CREATE VIEW dbt2_latest_unpatched AS
SELECT plant
     , branch
     , sha
     , committed_at
     , warehouses
     , notpm
     , build_id
FROM (
    SELECT dim_plant.name AS plant
         , dim_branch.name AS branch
         , dim_commit.sha
         , dim_commit.committed_at
         , dim_dbt2_config.warehouses
         , fact_dbt2_result.notpm
         , fact_dbt2_result.build_id
         , row_number() OVER (
               PARTITION BY fact_dbt2_result.plant_key
                          , fact_dbt2_result.branch_key
                          , fact_dbt2_result.commit_key
                          , dim_dbt2_config.warehouses
               ORDER BY fact_build.completed_at DESC
           ) AS latest
    FROM fact_dbt2_result
         JOIN fact_build
           ON fact_build.build_id = fact_dbt2_result.build_id
          AND fact_build.result_key = 0
         JOIN dim_build_kind
           ON dim_build_kind.build_kind_key =
              fact_dbt2_result.build_kind_key
          AND NOT dim_build_kind.postgresql_patched
          AND NOT dim_build_kind.dbt_patched
         JOIN dim_plant
           ON dim_plant.plant_key = fact_dbt2_result.plant_key
         JOIN dim_branch
           ON dim_branch.branch_key = fact_dbt2_result.branch_key
         JOIN dim_commit
           ON dim_commit.commit_key = fact_dbt2_result.commit_key
         LEFT OUTER JOIN dim_dbt2_config
           ON dim_dbt2_config.dbt2_config_key =
              fact_dbt2_result.dbt2_config_key
) AS result
WHERE latest = 1;

-- The latest successful unpatched DBT-5 result for each plant, branch,
-- commit, and number of customers, which is what tools/report-dbt5.sh
-- plots.
CREATE VIEW dbt5_latest_unpatched AS
SELECT plant
     , branch
     , sha
     , committed_at
     , customers
     , trtps
     , build_id
FROM (
    SELECT dim_plant.name AS plant
         , dim_branch.name AS branch
         , dim_commit.sha
         , dim_commit.committed_at
         , dim_dbt5_config.customers
         , fact_dbt5_result.trtps
         , fact_dbt5_result.build_id
         , row_number() OVER (
               PARTITION BY fact_dbt5_result.plant_key
                          , fact_dbt5_result.branch_key
                          , fact_dbt5_result.commit_key
                          , dim_dbt5_config.customers
               ORDER BY fact_build.completed_at DESC
           ) AS latest
    FROM fact_dbt5_result
         JOIN fact_build
           ON fact_build.build_id = fact_dbt5_result.build_id
          AND fact_build.result_key = 0
         JOIN dim_build_kind
           ON dim_build_kind.build_kind_key =
              fact_dbt5_result.build_kind_key
          AND NOT dim_build_kind.postgresql_patched
          AND NOT dim_build_kind.dbt_patched
         JOIN dim_plant
           ON dim_plant.plant_key = fact_dbt5_result.plant_key
         JOIN dim_branch
           ON dim_branch.branch_key = fact_dbt5_result.branch_key
         JOIN dim_commit
           ON dim_commit.commit_key = fact_dbt5_result.commit_key
         LEFT OUTER JOIN dim_dbt5_config
           ON dim_dbt5_config.dbt5_config_key =
              fact_dbt5_result.dbt5_config_key
) AS result
WHERE latest = 1;
