-- Load the DBT-2 facts from the staged logs.  Run after load.sql in the
-- same transaction, so that the staged builds are in fact_build.

-- The parameters block that the test step prints, for example
-- "* SCALE FACTOR (WAREHOUSES): 1".  Forced builds and builds that use
-- the worker's configuration file print the same block.
CREATE TEMPORARY TABLE dbt2_parameter ON COMMIT DROP AS
SELECT log_line.buildid
     , max(parameter.field[2]) FILTER (
           WHERE parameter.field[1] = 'SCALE FACTOR (WAREHOUSES)'
       )::bigint AS warehouses
     , max(parameter.field[2]) FILTER (
           WHERE parameter.field[1] = 'DURATION OF TEST (seconds)'
       )::bigint AS duration_seconds
     , max(parameter.field[2]) FILTER (
           WHERE parameter.field[1] = 'TERMINALS PER WAREHOUSE'
       )::bigint AS terminals_per_warehouse
     , max(parameter.field[2]) FILTER (
           WHERE parameter.field[1] = 'DATABASE CONNECTIONS'
       )::bigint AS database_connections
     , max(parameter.field[2]) FILTER (
           WHERE parameter.field[1] = 'TERMINAL PROCESSES'
       )::bigint AS terminal_processes
     , max(parameter.field[2]) FILTER (
           WHERE parameter.field[1] = 'WAREHOUSES PER DRIVER/CLIENT PAIR'
       )::bigint AS warehouses_per_driver
FROM staging.log_line
     CROSS JOIN LATERAL
         regexp_match(log_line.text, '^\* ([^:]+): ([0-9]+)$')
             AS parameter (field)
WHERE log_line.step IN ('Performance test', 'Performance test (force)')
  AND log_line.stream = 'o'
  AND parameter.field IS NOT NULL
GROUP BY log_line.buildid;

-- The totals under the summary table, for example
-- "* Throughput: 14259.50 new-order transactions per minute (NOTPM)".
CREATE TEMPORARY TABLE dbt2_summary ON COMMIT DROP AS
SELECT log_line.buildid
     , max(total.field[2]) FILTER (WHERE total.field[1] = 'Throughput')
           ::double precision AS notpm
     , max(total.field[2]) FILTER (WHERE total.field[1] = 'Duration')
           ::double precision AS duration_minutes
     , max(total.field[2]) FILTER (WHERE total.field[1] = 'Unknown Errors')
           ::bigint AS unknown_errors
     , max(total.field[2]) FILTER (WHERE total.field[1] = 'Ramp Up Time')
           ::double precision AS ramp_up_minutes
FROM staging.log_line
     CROSS JOIN LATERAL
         regexp_match(log_line.text, '^\* ([^:]+): ([0-9]+(\.[0-9]+)?)')
             AS total (field)
WHERE log_line.step = 'DBT-2 Summary'
  AND log_line.stream = 'o'
  AND total.field IS NOT NULL
GROUP BY log_line.buildid;

-- The rows of the summary table, which give for each transaction type
-- its share of the mix, its average and 90th percentile response
-- times, its total, and its rollbacks as a count and a share, for
-- example "New Order 44.78 0.003 0.003 28519 296 1.04" with the
-- columns padded by spaces.
CREATE TEMPORARY TABLE dbt2_summary_transaction ON COMMIT DROP AS
SELECT log_line.buildid
     , summary_row.field[1] AS name
     , summary_row.field[2]::double precision AS mix_percent
     , summary_row.field[3]::double precision AS response_time_average_seconds
     , summary_row.field[4]::double precision AS response_time_90th_seconds
     , summary_row.field[5]::bigint AS transactions
     , summary_row.field[6]::bigint AS rollbacks
     , summary_row.field[7]::double precision AS rollback_percent
FROM staging.log_line
     CROSS JOIN LATERAL
         regexp_match(
             log_line.text
           , '^ *([A-Za-z][A-Za-z ]*[A-Za-z]) +([0-9.]+) +([0-9.]+)'
             ' +([0-9.]+) +([0-9]+) +([0-9]+) +([0-9.]+) *$'
         ) AS summary_row (field)
WHERE log_line.step = 'DBT-2 Summary'
  AND log_line.stream = 'o'
  AND summary_row.field IS NOT NULL;

INSERT INTO dim_dbt2_config (
    warehouses
  , duration_seconds
  , terminals_per_warehouse
  , database_connections
  , terminal_processes
  , warehouses_per_driver
)
SELECT DISTINCT warehouses
     , duration_seconds
     , terminals_per_warehouse
     , database_connections
     , terminal_processes
     , warehouses_per_driver
FROM dbt2_parameter
ON CONFLICT DO NOTHING;

INSERT INTO dim_dbt2_transaction (name)
SELECT DISTINCT name
FROM dbt2_summary_transaction
ON CONFLICT DO NOTHING;

INSERT INTO fact_dbt2_result (
    build_id
  , plant_key
  , branch_key
  , commit_key
  , build_kind_key
  , dbt2_config_key
  , completed_date_key
  , notpm
  , duration_minutes
  , unknown_errors
  , ramp_up_minutes
)
SELECT fact_build.build_id
     , fact_build.plant_key
     , fact_build.branch_key
     , fact_build.commit_key
     , fact_build.build_kind_key
     , dim_dbt2_config.dbt2_config_key
     , fact_build.completed_date_key
     , dbt2_summary.notpm
     , dbt2_summary.duration_minutes
     , dbt2_summary.unknown_errors
     , dbt2_summary.ramp_up_minutes
FROM dbt2_summary
     JOIN fact_build
       ON fact_build.build_id = dbt2_summary.buildid
     LEFT OUTER JOIN dbt2_parameter
       ON dbt2_parameter.buildid = dbt2_summary.buildid
     LEFT OUTER JOIN dim_dbt2_config
       ON (
              dim_dbt2_config.warehouses
            , dim_dbt2_config.duration_seconds
            , dim_dbt2_config.terminals_per_warehouse
            , dim_dbt2_config.database_connections
            , dim_dbt2_config.terminal_processes
            , dim_dbt2_config.warehouses_per_driver
          ) IS NOT DISTINCT FROM (
              dbt2_parameter.warehouses
            , dbt2_parameter.duration_seconds
            , dbt2_parameter.terminals_per_warehouse
            , dbt2_parameter.database_connections
            , dbt2_parameter.terminal_processes
            , dbt2_parameter.warehouses_per_driver
          )
     -- A build without a parameters block has no configuration row.
      AND dbt2_parameter.buildid IS NOT NULL
WHERE dbt2_summary.notpm IS NOT NULL
ON CONFLICT DO NOTHING;

INSERT INTO fact_dbt2_transaction (
    build_id
  , dbt2_transaction_key
  , plant_key
  , branch_key
  , commit_key
  , build_kind_key
  , dbt2_config_key
  , completed_date_key
  , mix_percent
  , response_time_average_seconds
  , response_time_90th_seconds
  , transactions
  , rollbacks
  , rollback_percent
)
SELECT fact_dbt2_result.build_id
     , dim_dbt2_transaction.dbt2_transaction_key
     , fact_dbt2_result.plant_key
     , fact_dbt2_result.branch_key
     , fact_dbt2_result.commit_key
     , fact_dbt2_result.build_kind_key
     , fact_dbt2_result.dbt2_config_key
     , fact_dbt2_result.completed_date_key
     , summary_transaction.mix_percent
     , summary_transaction.response_time_average_seconds
     , summary_transaction.response_time_90th_seconds
     , summary_transaction.transactions
     , summary_transaction.rollbacks
     , summary_transaction.rollback_percent
FROM dbt2_summary_transaction AS summary_transaction
     JOIN fact_dbt2_result
       ON fact_dbt2_result.build_id = summary_transaction.buildid
     JOIN dim_dbt2_transaction
       ON dim_dbt2_transaction.name = summary_transaction.name
ON CONFLICT DO NOTHING;
