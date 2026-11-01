-- Load the DBT-5 facts from the staged logs.  Run after load.sql in the
-- same transaction, so that the staged builds are in fact_build.

-- The number of users that the test step starts, which it prints as,
-- for example, "1 user(s) started.".
CREATE TEMPORARY TABLE dbt5_user ON COMMIT DROP AS
SELECT log_line.buildid
     , max(started.field[1])::bigint AS users
FROM staging.log_line
     CROSS JOIN LATERAL
         regexp_match(log_line.text, '^([0-9]+) user\(s\) started\.$')
             AS started (field)
WHERE log_line.step IN ('Performance test', 'Performance test (force)')
  AND log_line.stream = 'o'
  AND started.field IS NOT NULL
GROUP BY log_line.buildid;

-- Forced builds record the number of initial trade days as a property.
CREATE TEMPORARY TABLE dbt5_trade_days ON COMMIT DROP AS
SELECT buildid
     , (value #>> '{}')::bigint AS initial_trade_days
FROM staging.build_property
WHERE name = 'initial_trade_days'
  AND value #>> '{}' ~ '^[0-9]+$';

-- The totals at the top and the bottom of the summary, for example
-- "Reported Throughput: 69.06 trtps  Configured Customers: 1000" and
-- "Ramp-up Time (minutes) 0.1", with the columns padded by spaces.
CREATE TEMPORARY TABLE dbt5_summary ON COMMIT DROP AS
SELECT log_line.buildid
     , max(throughput.field[1])::double precision AS trtps
     , max(throughput.field[2])::bigint AS customers
     , max(timing.field[2]) FILTER (
           WHERE timing.field[1] = 'Ramp-up Time (minutes)'
       )::double precision AS ramp_up_minutes
     , max(timing.field[2]) FILTER (
           WHERE timing.field[1] = 'Measurement Interval (minutes)'
       )::double precision AS measurement_interval_minutes
     , max(timing.field[2]) FILTER (
           WHERE timing.field[1] = 'Total Number of Transactions'
                                   ' Completed in Measurement Interval'
       )::bigint AS transactions
FROM staging.log_line
     LEFT OUTER JOIN LATERAL
         regexp_match(
             log_line.text
           , '^Reported Throughput: +([0-9]+(?:\.[0-9]+)?) trtps'
             ' +Configured Customers: +([0-9]+)'
         ) AS throughput (field)
       ON true
     LEFT OUTER JOIN LATERAL
         regexp_match(
             log_line.text
           , '^ *(Ramp-up Time \(minutes\)'
             '|Measurement Interval \(minutes\)'
             '|Total Number of Transactions Completed in Measurement'
             ' Interval) +([0-9]+(?:\.[0-9]+)?) *$'
         ) AS timing (field)
       ON true
WHERE log_line.step = 'DBT-5 Summary'
  AND log_line.stream = 'o'
  AND (throughput.field IS NOT NULL OR timing.field IS NOT NULL)
GROUP BY log_line.buildid;

-- The rows of the response time table, which give for each transaction
-- type its minimum, average, 90th percentile, and maximum response
-- times, for example "Broker Volume 0.00 0.00 0.00 0.01".
CREATE TEMPORARY TABLE dbt5_response_time ON COMMIT DROP AS
SELECT log_line.buildid
     , response.field[1] AS name
     , nullif(response.field[2], 'N/A')::double precision AS minimum
     , nullif(response.field[3], 'N/A')::double precision AS average
     , nullif(response.field[4], 'N/A')::double precision AS ninetieth
     , nullif(response.field[5], 'N/A')::double precision AS maximum
FROM staging.log_line
     CROSS JOIN LATERAL
         regexp_match(
             log_line.text
           , '^ *([A-Za-z][A-Za-z ]*[A-Za-z]) +([0-9.]+|N/A)'
             ' +([0-9.]+|N/A) +([0-9.]+|N/A) +([0-9.]+|N/A) *$'
         ) AS response (field)
WHERE log_line.step = 'DBT-5 Summary'
  AND log_line.stream = 'o'
  AND response.field IS NOT NULL;

-- The rows of the transaction mix table, which give for each
-- transaction type its count, its share of the mix, and its rollbacks,
-- warnings, and invalid results, for example
-- "Trade Order 10144 10.294 126 0 0".
CREATE TEMPORARY TABLE dbt5_mix ON COMMIT DROP AS
SELECT log_line.buildid
     , mix.field[1] AS name
     , mix.field[2]::bigint AS transactions
     , nullif(mix.field[3], 'N/A')::double precision AS mix_percent
     , mix.field[4]::bigint AS rollbacks
     , mix.field[5]::bigint AS warnings
     , mix.field[6]::bigint AS invalid
FROM staging.log_line
     CROSS JOIN LATERAL
         regexp_match(
             log_line.text
           , '^ *([A-Za-z][A-Za-z ]*[A-Za-z]) +([0-9]+) +([0-9.]+|N/A)'
             ' +([0-9]+) +([0-9]+) +([0-9]+) *$'
         ) AS mix (field)
WHERE log_line.step = 'DBT-5 Summary'
  AND log_line.stream = 'o'
  AND mix.field IS NOT NULL;

-- Each build's configuration, from the summary, the test step, and the
-- build properties.
CREATE TEMPORARY TABLE dbt5_config ON COMMIT DROP AS
SELECT dbt5_summary.buildid
     , dbt5_summary.customers
     , dbt5_user.users
     , dbt5_trade_days.initial_trade_days
FROM dbt5_summary
     LEFT OUTER JOIN dbt5_user
       ON dbt5_user.buildid = dbt5_summary.buildid
     LEFT OUTER JOIN dbt5_trade_days
       ON dbt5_trade_days.buildid = dbt5_summary.buildid;

INSERT INTO dim_dbt5_config (customers, users, initial_trade_days)
SELECT DISTINCT customers
     , users
     , initial_trade_days
FROM dbt5_config
ON CONFLICT DO NOTHING;

INSERT INTO dim_dbt5_transaction (name)
SELECT name FROM dbt5_response_time
UNION
SELECT name FROM dbt5_mix
ON CONFLICT DO NOTHING;

INSERT INTO fact_dbt5_result (
    build_id
  , plant_key
  , branch_key
  , commit_key
  , build_kind_key
  , dbt5_config_key
  , completed_date_key
  , trtps
  , ramp_up_minutes
  , measurement_interval_minutes
  , transactions
)
SELECT fact_build.build_id
     , fact_build.plant_key
     , fact_build.branch_key
     , fact_build.commit_key
     , fact_build.build_kind_key
     , dim_dbt5_config.dbt5_config_key
     , fact_build.completed_date_key
     , dbt5_summary.trtps
     , dbt5_summary.ramp_up_minutes
     , dbt5_summary.measurement_interval_minutes
     , dbt5_summary.transactions
FROM dbt5_summary
     JOIN fact_build
       ON fact_build.build_id = dbt5_summary.buildid
     JOIN dbt5_config
       ON dbt5_config.buildid = dbt5_summary.buildid
     JOIN dim_dbt5_config
       ON (
              dim_dbt5_config.customers
            , dim_dbt5_config.users
            , dim_dbt5_config.initial_trade_days
          ) IS NOT DISTINCT FROM (
              dbt5_config.customers
            , dbt5_config.users
            , dbt5_config.initial_trade_days
          )
WHERE dbt5_summary.trtps IS NOT NULL
ON CONFLICT DO NOTHING;

INSERT INTO fact_dbt5_transaction (
    build_id
  , dbt5_transaction_key
  , plant_key
  , branch_key
  , commit_key
  , build_kind_key
  , dbt5_config_key
  , completed_date_key
  , response_time_minimum_seconds
  , response_time_average_seconds
  , response_time_90th_seconds
  , response_time_maximum_seconds
  , transactions
  , mix_percent
  , rollbacks
  , warnings
  , invalid
)
SELECT fact_dbt5_result.build_id
     , dim_dbt5_transaction.dbt5_transaction_key
     , fact_dbt5_result.plant_key
     , fact_dbt5_result.branch_key
     , fact_dbt5_result.commit_key
     , fact_dbt5_result.build_kind_key
     , fact_dbt5_result.dbt5_config_key
     , fact_dbt5_result.completed_date_key
     , summary_row.minimum
     , summary_row.average
     , summary_row.ninetieth
     , summary_row.maximum
     , summary_row.transactions
     , summary_row.mix_percent
     , summary_row.rollbacks
     , summary_row.warnings
     , summary_row.invalid
FROM (
    SELECT coalesce(response.buildid, mix.buildid) AS buildid
         , coalesce(response.name, mix.name) AS name
         , response.minimum
         , response.average
         , response.ninetieth
         , response.maximum
         , mix.transactions
         , mix.mix_percent
         , mix.rollbacks
         , mix.warnings
         , mix.invalid
    FROM dbt5_response_time AS response
         FULL OUTER JOIN dbt5_mix AS mix
           ON mix.buildid = response.buildid
          AND mix.name = response.name
) AS summary_row
     JOIN fact_dbt5_result
       ON fact_dbt5_result.build_id = summary_row.buildid
     JOIN dim_dbt5_transaction
       ON dim_dbt5_transaction.name = summary_row.name
ON CONFLICT DO NOTHING;
