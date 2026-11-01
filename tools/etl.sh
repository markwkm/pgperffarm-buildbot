#!/bin/sh
# Load the test results that the Buildbot master records into the data
# warehouse.  Each run loads the builds that finished since the last
# run.  See the "Data warehouse" section in README.rst.

set -e

SOURCEDB="${SOURCEDB:-perffarm}"
WAREHOUSEDB="${WAREHOUSEDB:-perffarm_warehouse}"
PGGITDIR="${PGGITDIR:-/usr/local/src/postgres}"
SQLDIR="$(cd "$(dirname "${0}")/../warehouse" && pwd)"

# The steps whose logs the transformations parse.
STEPS="'DBT-2 Summary', 'DBT-5 Summary', 'Performance test',
		'Performance test (force)'"

source_psql()
{
	psql -X -q -v ON_ERROR_STOP=1 -d "${SOURCEDB}" "$@"
}

warehouse_psql()
{
	psql -X -q -v ON_ERROR_STOP=1 -d "${WAREHOUSEDB}" "$@"
}

WORKDIR="$(mktemp -d)"
trap 'rm -rf "${WORKDIR}"' EXIT

LASTBUILDID="$(warehouse_psql -At -c "SELECT last_buildid FROM etl.state")"

# Every build at or below this ID has finished, so the next run can
# start after it.  Read it before extracting, so that every build it
# covers was finished when the extract ran.
NEXTBUILDID="$(source_psql -At << __SQL__
SELECT coalesce(
           (
               SELECT min(id) - 1
               FROM builds
               WHERE id > ${LASTBUILDID}
                 AND complete_at IS NULL
           )
         , (SELECT max(id) FROM builds)
         , ${LASTBUILDID}
       );
__SQL__
)"

# The extract reads log text with SQL, which works only for chunks that
# Buildbot stored uncompressed.
COMPRESSED="$(source_psql -At << __SQL__
SELECT count(*)
FROM builds
     JOIN steps
       ON steps.buildid = builds.id
      AND steps.name IN (${STEPS})
     JOIN logs
       ON logs.stepid = steps.id
     JOIN logchunks
       ON logchunks.logid = logs.id
      AND logchunks.compressed <> 0
WHERE builds.id > ${LASTBUILDID}
  AND builds.complete_at IS NOT NULL;
__SQL__
)"
if [ "${COMPRESSED}" -ne 0 ]; then
	echo "ERROR: ${COMPRESSED} log chunks to load are compressed;" \
			"run \"buildbot cleanupdb --force\" to store them" \
			"uncompressed" >&2
	exit 1
fi

source_psql -o "${WORKDIR}/build.csv" << __SQL__
COPY (
    SELECT builds.id
         , builders.name
         , workers.name
         , to_timestamp(builds.started_at)
         , to_timestamp(builds.complete_at)
         , builds.results
         , EXISTS (
               SELECT 1
               FROM buildrequests
                    JOIN buildset_sourcestamps
                      ON buildset_sourcestamps.buildsetid =
                         buildrequests.buildsetid
                    JOIN sourcestamps
                      ON sourcestamps.id =
                         buildset_sourcestamps.sourcestampid
               WHERE buildrequests.id = builds.buildrequestid
                 AND sourcestamps.patchid IS NOT NULL
           )
    FROM builds
         JOIN builders
           ON builders.id = builds.builderid
         JOIN workers
           ON workers.id = builds.workerid
    WHERE builds.id > ${LASTBUILDID}
      AND builds.complete_at IS NOT NULL
)
TO STDOUT (FORMAT csv);
__SQL__

source_psql -o "${WORKDIR}/build_property.csv" << __SQL__
COPY (
    SELECT build_properties.buildid
         , build_properties.name
         , build_properties.value
         , build_properties.source
    FROM builds
         JOIN build_properties
           ON build_properties.buildid = builds.id
    WHERE builds.id > ${LASTBUILDID}
      AND builds.complete_at IS NOT NULL
)
TO STDOUT (FORMAT csv);
__SQL__

# Each chunk holds the lines from first_line to last_line, separated by
# newlines, and each line starts with its stream character.
source_psql -o "${WORKDIR}/log_line.csv" << __SQL__
COPY (
    SELECT steps.buildid
         , steps.name
         , logs.name
         , logchunks.first_line + chunk_line.number - 1
         , left(chunk_line.text, 1)
         , substr(chunk_line.text, 2)
    FROM builds
         JOIN steps
           ON steps.buildid = builds.id
          AND steps.name IN (${STEPS})
         JOIN logs
           ON logs.stepid = steps.id
         JOIN logchunks
           ON logchunks.logid = logs.id
         CROSS JOIN LATERAL
             regexp_split_to_table(
                 convert_from(logchunks.content, 'UTF8')
               , E'\\n'
             ) WITH ORDINALITY AS chunk_line (text, number)
    WHERE builds.id > ${LASTBUILDID}
      AND builds.complete_at IS NOT NULL
)
TO STDOUT (FORMAT csv);
__SQL__

# Load the staged rows in one transaction that holds an advisory lock,
# so that a second run waits instead of emptying the staging tables
# while this run loads them.  The lock key is the object ID of the
# state table, which is unique in the warehouse database.  The
# watermark only moves forward, because a run that waited may have
# read an older one.
warehouse_psql -At << __SQL__
BEGIN;
-- \\gset discards the lock function's empty result.
SELECT pg_advisory_xact_lock('etl.state'::regclass::oid::bigint) \\gset
TRUNCATE staging.build, staging.build_property, staging.log_line;
\\copy staging.build FROM '${WORKDIR}/build.csv' (FORMAT csv)
\\copy staging.build_property FROM '${WORKDIR}/build_property.csv' (FORMAT csv)
\\copy staging.log_line FROM '${WORKDIR}/log_line.csv' (FORMAT csv)
SELECT 'loaded ' || count(*) || ' new builds'
FROM staging.build
WHERE buildid NOT IN (SELECT build_id FROM fact_build);
\\i '${SQLDIR}/load.sql'
\\i '${SQLDIR}/dbt2.sql'
\\i '${SQLDIR}/dbt5.sql'
UPDATE etl.state SET last_buildid = greatest(last_buildid, ${NEXTBUILDID});
COMMIT;
__SQL__

# Look up the commits that have no commit time yet, which are the new
# commits and the commits that earlier runs could not find in the git
# clone.  Setting a time twice sets the same value, so this step needs
# no lock.
warehouse_psql -At -o "${WORKDIR}/sha.txt" \
		-c "SELECT sha FROM dim_commit WHERE committed_at IS NULL"

: > "${WORKDIR}/commit.csv"
if [ -d "${PGGITDIR}" ]; then
	while IFS= read -r SHA; do
		# Pass only hexadecimal object names to git.
		case "${SHA}" in
		''|*[!0-9a-f]*)
			continue
			;;
		esac
		TIMES="$(git -C "${PGGITDIR}" show -s --format="%ct,%at" \
				"${SHA}" -- 2> /dev/null)" || continue
		echo "${SHA},${TIMES}" >> "${WORKDIR}/commit.csv"
	done < "${WORKDIR}/sha.txt"
else
	echo "WARNING: ${PGGITDIR} not found; commit times not loaded" >&2
fi

warehouse_psql << __SQL__
CREATE TEMPORARY TABLE commit_time (
    sha text PRIMARY KEY,
    committed_at bigint NOT NULL,
    authored_at bigint NOT NULL
);
\\copy commit_time FROM '${WORKDIR}/commit.csv' (FORMAT csv)
UPDATE dim_commit
SET committed_at = to_timestamp(commit_time.committed_at)
  , authored_at = to_timestamp(commit_time.authored_at)
FROM commit_time
WHERE commit_time.sha = dim_commit.sha
  AND dim_commit.committed_at IS NULL;
__SQL__

echo "every build up to build $(warehouse_psql -At \
		-c "SELECT last_buildid FROM etl.state") is loaded"
