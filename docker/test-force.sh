#!/bin/sh
# Force builds of a test, dbt2 unless the first argument names another
# test, of specific PostgreSQL revisions: the pinned baseline commit on
# worker1 and the poller test's src/ commit on worker2, in parallel.
# Wait for both builds and verify each checked out the requested
# revision by comparing the got_revision property, which also
# exercises the source step ordering that keeps the PostgreSQL revision
# in got_revision.  Run from the top of this repository while the
# compose environment is up.
set -e

# shellcheck source=docker/testlib.sh
. ./docker/testlib.sh
# shellcheck source=docker/fixture.sh
. ./docker/fixture.sh

wait_api

TEST="${1:-dbt2}"
PARAMS="$(force_params "${TEST}")"

bb_login

# Queue a forced build of ${TEST} of a revision on a worker and print
# the resulting build request id.
force()
{
	python3 -c "import json, sys
params = json.loads(sys.argv[1])
params.update(reason='forced revision test', branch='master',
              revision=sys.argv[2])
print(json.dumps({'jsonrpc': '2.0', 'method': 'force', 'id': 1,
                  'params': params}))" "${PARAMS}" "${2}" \
			| curl -s -b "${COOKIES}" \
			-H 'Content-Type: application/json' --data @- \
			"${BUILDBOTURL}/api/v2/forceschedulers/run-${TEST}-${1}" \
			| python3 -c \
			"import json, sys
result = json.load(sys.stdin)['result']
print(list(result[1].values())[0])"
}

echo "forcing ${TEST} of baseline ${BASELINE} on worker1"
BRID1="$(force worker1 "${BASELINE}")"
echo "forcing ${TEST} of src/ commit ${COMMIT_SRC} on worker2"
BRID2="$(force worker2 "${COMMIT_SRC}")"

wait_build "${BRID1}" "${BASELINE}"
wait_build "${BRID2}" "${COMMIT_SRC}"
echo "PASS: forced ${TEST} revision builds completed"
