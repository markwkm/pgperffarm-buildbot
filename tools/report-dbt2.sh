#!/bin/sh

CSVEXPORT="export-dbt2.csv"
CSVREPORT="report-dbt2.csv"
CSVSORTED="sorted-dbt2.csv"
PGGITDIR="${PGGITDIR:-/usr/local/src/postgres}"
PLOTSIZE="1600,1000"

# The results are read from the log text that the Buildbot database
# stores, which works only for log chunks stored uncompressed.
COMPRESSED="$(psql -X -At -d perffarm << '__SQL__'
SELECT count(*)
FROM builders
     JOIN builds
       ON builds.builderid = builders.id
     JOIN steps
       ON steps.buildid = builds.id
      AND steps.name IN (
          'DBT-2 Summary'
        , 'Performance test'
        , 'Performance test (force)'
      )
     JOIN logs
       ON logs.stepid = steps.id
     JOIN logchunks
       ON logchunks.logid = logs.id
      AND logchunks.compressed <> 0
WHERE builders.name = 'dbt2'
   OR builders.name LIKE 'dbt2-%';
__SQL__
)"
if [ -z "${COMPRESSED}" ]; then
	echo "ERROR: cannot count the compressed DBT-2 log chunks" >&2
	exit 1
fi
if [ "${COMPRESSED}" -ne 0 ]; then
	echo "ERROR: ${COMPRESSED} DBT-2 log chunks are compressed;" \
			"run \"buildbot cleanupdb --force\" to store them" \
			"uncompressed" >&2
	exit 1
fi

psql -X -d perffarm -o "${CSVEXPORT}" << '__SQL__'
COPY (
    WITH build AS (
        SELECT builds.complete_at
             , workers.name AS plant
             , coalesce(btrim(branch.value, '"'), '') AS branch
             , coalesce(
                   nullif(btrim(revision.value, '"'), '')
                 , btrim(got_revision.value, '"')
               ) AS revision
             , btrim(scale.value, '"') AS scale
             , (
                   SELECT string_agg(
                              convert_from(logchunks.content, 'UTF8')
                            , E'\n'
                              ORDER BY logs.id, logchunks.first_line
                          )
                   FROM steps
                        JOIN logs
                          ON logs.stepid = steps.id
                        JOIN logchunks
                          ON logchunks.logid = logs.id
                   WHERE steps.buildid = builds.id
                     AND steps.name IN (
                                      'DBT-2 Summary'
                                  )
               ) AS summary
             , (
                   SELECT string_agg(
                              convert_from(logchunks.content, 'UTF8')
                            , E'\n'
                              ORDER BY logs.id, logchunks.first_line
                          )
                   FROM steps
                        JOIN logs
                          ON logs.stepid = steps.id
                        JOIN logchunks
                          ON logchunks.logid = logs.id
                   WHERE steps.buildid = builds.id
                     AND steps.name IN (
                                      'Performance test'
                                      , 'Performance test (force)'
                                  )
               ) AS test
        FROM workers
             JOIN builds
               ON builds.workerid = workers.id
              AND builds.results = 0
             JOIN builders
               ON builders.id = builderid
              AND (
                       builders.name = 'dbt2'
                    OR builders.name LIKE 'dbt2-%'
                  )
             JOIN build_properties AS branch
               ON branch.buildid = builds.id
              AND branch.name = 'branch'
              AND branch.value <> '""'
             JOIN build_properties AS revision
               ON revision.buildid = builds.id
              AND revision.name = 'revision'
             JOIN build_properties AS got_revision
               ON got_revision.buildid = builds.id
              AND got_revision.name = 'got_revision'
             LEFT OUTER JOIN build_properties AS scale
               ON scale.buildid = builds.id
              AND scale.name = 'warehouses'
        -- Skip patched builds: forced builds carry uploaded patches
        -- as properties, and try builds attach the patch to the
        -- build's source stamp.
        WHERE NOT EXISTS (
                  SELECT 1
                  FROM build_properties AS patch
                  WHERE patch.buildid = builds.id
                    AND patch.name IN ('postgresql.patch', 'dbt.patch')
                    AND patch.value <> '""'
              )
          AND NOT EXISTS (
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
    )
    , result AS (
        SELECT plant
             , branch
             , revision
             , complete_at
             , (
                   regexp_match(
                       summary
                     , 'Throughput: ([0-9]+(\.[0-9]+)?)'
                   )
               )[1] AS metric
             -- Forced builds record the scale factor as a property, and
             -- the other builds print it in their logs.
             , coalesce(
                   scale
                 , (
                       regexp_match(
                           test
                         , 'SCALE FACTOR \(WAREHOUSES\): ([0-9]+)'
                       )
                   )[1]
               ) AS warehouses
        FROM build
        WHERE summary IS NOT NULL
    )
    , ranked AS (
        SELECT result.*
             , row_number() OVER (
                   PARTITION BY plant, branch, revision, warehouses
                   ORDER BY complete_at DESC
               ) AS latest
        FROM result
    )
    SELECT plant
         , branch
         , revision
         , metric
         , warehouses
    FROM ranked
    WHERE latest = 1
)
TO STDOUT
(FORMAT csv, HEADER TRUE, DELIMITER ' ', NULL 'NULL');
__SQL__

HEADER="$(head -n 1 "${CSVEXPORT}") ctime"

(cd "${PGGITDIR}" && git fetch -q --all && git pull -q)

echo "${HEADER}" > "${CSVREPORT}"
tail -n +2 "${CSVEXPORT}" | while IFS= read -r LINE; do
	COMMIT="$(echo "${LINE}" | cut -d " " -f 3)"
	CTIME="$(cd "${PGGITDIR}" && git show -s --format="%ct" "${COMMIT}")"
	echo "${LINE} ${CTIME}" >> "${CSVREPORT}"
done

tail -n +2 "${CSVREPORT}" | sort -t " " -k 6 -n > "${CSVSORTED}"

BRANCHES="$(tail -n +2 "${CSVEXPORT}" | cut -d " " -f 2 | sort -u | xargs)"
PLANTS="$(tail -n +2 "${CSVEXPORT}" | cut -d " " -f 1 | sort -u | xargs)"
SCALES="$(tail -n +2 "${CSVSORTED}" | cut -d " " -f 5 | sort -u | xargs)"

TMPFILELIST=""
for SCALE in ${SCALES}; do
	TMPFILESCALE="$(mktemp)"
	TMPFILELIST="${TMPFILELIST} ${TMPFILESCALE}"
	awk -F " " "\$5 == \"${SCALE}\"" "${CSVSORTED}" >> "${TMPFILESCALE}"

	for PLANT in ${PLANTS}; do
		COUNT=0
		PLOTLIST=""
		for BRANCH in ${BRANCHES}; do
			TMPFILE="$(mktemp)"
			TMPFILELIST="${TMPFILELIST} ${TMPFILE}"

			echo "${HEADER}" > "${TMPFILE}"
			awk -F " " "\$1 == \"${PLANT}\" && \$2 == \"${BRANCH}\"" \
					"${TMPFILESCALE}" >> "${TMPFILE}"

			LINES="$(wc -l "${TMPFILE}" | cut -d " " -f 1)"
			if [ "${LINES}" -eq 1 ]; then
				continue
			fi

			COUNT=$(( COUNT + 1 ))
			if [ ${COUNT} -gt 1 ]; then
				PLOTLIST="${PLOTLIST},"
			fi
			PLOTLIST="${PLOTLIST}'${TMPFILE}' using 'ctime':'metric' title '${BRANCH}' noenhanced with linespoints"
		done

		if [ -z "${PLOTLIST}" ]; then
			continue
		fi

		gnuplot <<- __PLOT__
			set xdata time
			set timefmt "%s"
			set terminal pngcairo size ${PLOTSIZE}
			set xlabel "Time"
			set xtics rotate
			set xtics format "%Y-%m-%d"
			set grid
			set title "DBT-2 Results ${PLANT} ${SCALE} Warehouses" noenhanced
			set output 'dbt2-${PLANT}-${SCALE}.png'
			set ylabel "New Orders / Minute"
			set yrange [0:*]
			set key below
			plot ${PLOTLIST}
		__PLOT__
	done
done

if [ -n "${TMPFILELIST}" ]; then
	echo "${TMPFILELIST}" | xargs rm
fi
