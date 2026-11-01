-- Load the dimensions and the build fact table from the staging
-- tables.  tools/etl.sh runs this file in the same transaction as the
-- test-specific files.

-- Fill every date from the earliest to the latest one seen, so that
-- the date dimension has no gaps.
INSERT INTO dim_date (
    date_key
  , date
  , year
  , quarter
  , month
  , day
  , iso_year
  , iso_week
  , iso_day_of_week
)
SELECT to_char(day, 'YYYYMMDD')::bigint
     , day
     , extract(year FROM day)
     , extract(quarter FROM day)
     , extract(month FROM day)
     , extract(day FROM day)
     , extract(isoyear FROM day)
     , extract(week FROM day)
     , extract(isodow FROM day)
FROM (
    SELECT generate_series(
               least(min(day), (SELECT min(date) FROM dim_date))
             , greatest(max(day), (SELECT max(date) FROM dim_date))
             , interval '1 day'
           )::date AS day
    FROM (
        SELECT (started_at AT TIME ZONE 'UTC')::date AS day
        FROM staging.build
        UNION ALL
        SELECT (complete_at AT TIME ZONE 'UTC')::date
        FROM staging.build
    ) AS build_day
) AS calendar
ON CONFLICT DO NOTHING;

INSERT INTO dim_plant (name)
SELECT DISTINCT workername
FROM staging.build_attribute
ON CONFLICT DO NOTHING;

INSERT INTO dim_branch (name)
SELECT DISTINCT branch
FROM staging.build_attribute
WHERE branch IS NOT NULL
ON CONFLICT DO NOTHING;

INSERT INTO dim_commit (sha)
SELECT DISTINCT sha
FROM staging.build_attribute
WHERE sha IS NOT NULL
ON CONFLICT DO NOTHING;

INSERT INTO dim_build_kind (
    trigger
  , postgresql_patched
  , dbt_patched
  , custom_conf
)
SELECT DISTINCT trigger
     , postgresql_patched
     , dbt_patched
     , custom_conf
FROM staging.build_attribute
ON CONFLICT DO NOTHING;

INSERT INTO fact_build (
    build_id
  , test
  , builder
  , plant_key
  , branch_key
  , commit_key
  , build_kind_key
  , result_key
  , started_date_key
  , completed_date_key
  , started_at
  , completed_at
  , elapsed_seconds
)
SELECT build.buildid
     , build.test
     , build.buildername
     , dim_plant.plant_key
     , dim_branch.branch_key
     , dim_commit.commit_key
     , dim_build_kind.build_kind_key
     , build.results
     , started.date_key
     , completed.date_key
     , build.started_at
     , build.complete_at
     , extract(epoch FROM build.complete_at - build.started_at)
FROM staging.build_attribute AS build
     JOIN dim_plant
       ON dim_plant.name = build.workername
     LEFT OUTER JOIN dim_branch
       ON dim_branch.name = build.branch
     LEFT OUTER JOIN dim_commit
       ON dim_commit.sha = build.sha
     JOIN dim_build_kind
       ON dim_build_kind.trigger = build.trigger
      AND dim_build_kind.postgresql_patched = build.postgresql_patched
      AND dim_build_kind.dbt_patched = build.dbt_patched
      AND dim_build_kind.custom_conf = build.custom_conf
     JOIN dim_date AS started
       ON started.date = (build.started_at AT TIME ZONE 'UTC')::date
     JOIN dim_date AS completed
       ON completed.date = (build.complete_at AT TIME ZONE 'UTC')::date
ON CONFLICT DO NOTHING;
