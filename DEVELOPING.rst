Developing the PostgreSQL(R) Performance Farm Buildbot
======================================================

This document describes a Docker Compose environment that runs a
Buildbot master, its database, and two workers on one host.  Use it to
test changes to the Buildbot configuration, and to develop tools that
work with the data a Buildbot master records.  ``README.rst`` describes
how to set up and use a Buildbot master.

------------------------------
The Docker Compose environment
------------------------------

A Docker Compose environment is provided for functional testing of the
whole system: a Buildbot master built from this repository, a PostgreSQL
server holding the Buildbot master's database, and two workers built
from the `pgperffarm-worker
<https://github.com/PGPerfFarm/pgperffarm-worker>`_ repository.  Its
builds record the same kinds of steps, logs, and properties as the
builds of any other Buildbot master that runs this configuration, but
their performance results are not meaningful.

Build and start everything::

    docker compose up --build

The web interface is served at http://localhost:8010/ and the force
schedulers can be used after logging in as *admin@example.com* with
password *admin*.  See ``compose.yaml`` for all of the defaults.

Each build clones and compiles PostgreSQL from source, so the first
build on each worker takes a while.  The worker image's *WORKER_REF*
build argument pins the pgperffarm-worker revision being tested.

Each worker runs the dbt2 and dbt5 tests.  The dbt3 and dbt7 tests are
not configured, because they need TPC tools that cannot be
redistributed.  The DBT-5 kit includes a copy of the TPC-E Tools, so the
worker image builds them from the kit revision that its *DBT5_REF*
build argument names, by default the v0.11.0 tag.  The dbt5 builds
themselves still clone the kit's main branch.  The worker's DBT-5 test
configuration uses the smallest database that the kit accepts: 1000
customers, 1 user, and 1 day of initial trades.  The TPC-E Tools reject
0 days of initial trades.

----------------------
Running the test suite
----------------------

To go from nothing to a fully validated environment with one
command, run::

    sh docker/test-all.sh

It builds the images, starts the environment, waits for the workers
to connect, runs all of the test scripts described below, and waits
for every triggered build to finish.  It runs the forced revision,
patch submission, and buildbot try tests once for dbt2 and once for
dbt5, and then the git poller test once.  Expect several PostgreSQL
builds' worth of run time.

Each test script can also be run by itself against an environment that
is already running.  The forced revision, patch submission, and
buildbot try scripts test dbt2 by default.  Give the test name as the
first argument to test another one, for example::

    sh docker/test-force.sh dbt5

The forced builds use short runs: for dbt2, one warehouse, and for
dbt5, 1000 customers, 1 user, and 1 day of initial trades.  The
``force_params`` function in ``docker/testlib.sh`` holds these values.

Testing the git poller
~~~~~~~~~~~~~~~~~~~~~~

The Buildbot master image bakes a clone of postgres.git into
``/poll-repo`` with ``refs/heads/master`` pinned to the *POLL_BASELINE*
build argument, and the Buildbot master polls it (see *POLL_REPO* and
*POLL_INTERVAL* in ``compose.yaml``).  The baseline is the commit that
the REL_19_BETA1 tag names on the master branch, so that the tested
PostgreSQL includes the ``contrib/pg_plan_advice`` module.  The test
commits in ``docker/fixture.sh`` follow it on the master branch.
Because the clone contains history past the baseline, tests can advance
the branch through real commits with ``git update-ref`` and no network
access::

    sh docker/test-poller.sh

The script advances the master branch to a commit that does not touch
``src/`` and verifies that no build is triggered, then to a commit that
does and verifies that it queues one build of each test, dbt2 and
dbt5.  The *TESTS* environment variable lists the tests that the script
expects.  Since the commits are real postgres.git commits, the
triggered builds can run to completion.  Note the poller
copies the repository into its own working directory on the first poll
after the Buildbot master container is created.

Testing forced revisions
~~~~~~~~~~~~~~~~~~~~~~~~

To verify that forced builds test the requested commit, run::

    sh docker/test-force.sh

The script forces builds of two specific revisions, the pinned
baseline on worker1 and the poller test's ``src/`` commit on worker2,
waits for both builds to finish, and checks that each build's
got_revision property records the requested revision.  The two
builds compile PostgreSQL in parallel, so expect the script to run
for as long as the slower build.

Testing patch submission
~~~~~~~~~~~~~~~~~~~~~~~~

To verify the force upload parameters, run::

    sh docker/test-patch.sh

The script forces a build on worker1 that carries a PostgreSQL
patch, a DBT kit patch, and a ``work_mem`` override, then verifies
that both patches applied and that the override shows up in the
captured ``pg_settings`` output.

Testing buildbot try
~~~~~~~~~~~~~~~~~~~~

To verify patch submission with Buildbot's try command, run::

    sh docker/test-try.sh

The script submits a patch that creates a file under ``src/`` against a
pinned PostgreSQL revision, running the try client inside the Buildbot
master container, and verifies that the requested revision was checked
out, that the source step applied the patch, and that the build read its
parameters from the worker's test configuration.

------------------------------
Querying the Buildbot database
------------------------------

The Buildbot master stores its state, including the steps and logs of
every build, in the *perffarm* database of the *db* service.  The
database is stored inside that container, so removing the container, for
example with ``docker compose down``, deletes it, and a new container
starts with an empty database.  Recreating only the Buildbot master
container, as ``docker compose up --build`` does after a change to the
Buildbot master image, does not delete the database.

The server is published on port 5433 of the host's loopback
interface.  Connect as *buildbot* with password *buildbot*::

    psql -h localhost -p 5433 -U buildbot perffarm

To run the report scripts described in ``README.rst`` against the
compose environment, set the connection variables to these values::

    PGHOST=localhost PGPORT=5433 PGUSER=buildbot PGPASSWORD=buildbot \
        BUILDBOTURL=http://localhost:8010 PGGITDIR=/path/to/postgres \
        sh tools/report-dbt2.sh

The data warehouse described in ``README.rst`` can be created in the
same server.  The Buildbot master image contains a bare clone of
postgres.git at ``/poll-repo``, which holds the commits that the test
scripts build, so copy it out for the commit times::

    export PGHOST=localhost PGPORT=5433 PGUSER=buildbot \
        PGPASSWORD=buildbot
    createdb perffarm_warehouse
    psql -d perffarm_warehouse -f warehouse/schema.sql
    docker compose cp master:/poll-repo /tmp/poll-repo
    PGGITDIR=/tmp/poll-repo sh tools/etl.sh

The warehouse database is stored in the *db* container too, so removing
that container deletes it.
