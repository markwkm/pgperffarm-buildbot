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

----------------------
Running the test suite
----------------------

To go from nothing to a fully validated environment with one
command, run::

    sh docker/test-all.sh

It builds the images, starts the environment, waits for the workers
to connect, runs all of the test scripts described below, and waits
for every triggered build to finish.  Expect several PostgreSQL
builds' worth of run time.

Each test script can also be run by itself against an environment that
is already running.

Testing the git poller
~~~~~~~~~~~~~~~~~~~~~~

The Buildbot master image bakes a clone of postgres.git into
``/poll-repo`` with ``refs/heads/master`` pinned to the *POLL_BASELINE*
build argument, and the Buildbot master polls it (see *POLL_REPO* and
*POLL_INTERVAL* in ``compose.yaml``).  Because the clone contains
history past the baseline, tests can advance the branch through real
commits with ``git update-ref`` and no network access::

    sh docker/test-poller.sh

The script advances the master branch to a commit that does not touch
``src/`` and verifies that no build is triggered, then to a commit that
does and verifies that one is.  Since the commits are real postgres.git
commits, the triggered build can run to completion.  Note the poller
copies the repository into its own working directory on the first poll
after the Buildbot master container is created.

Testing forced revisions
~~~~~~~~~~~~~~~~~~~~~~~~

To verify that forced builds test the requested commit, run::

    sh docker/test-force.sh

The script forces dbt2 builds of two specific revisions, the pinned
baseline on worker1 and the poller test's ``src/`` commit on worker2,
waits for both builds to finish, and checks that each build's
got_revision property records the requested revision.  The two
builds compile PostgreSQL in parallel, so expect the script to run
for as long as the slower build.

Testing patch submission
~~~~~~~~~~~~~~~~~~~~~~~~

To verify the force upload parameters, run::

    sh docker/test-patch.sh

The script forces a dbt2 build on worker1 that carries a PostgreSQL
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

The report scripts in ``tools/`` run ``psql -d perffarm`` with the libpq
connection defaults and fetch build logs from the Buildbot master's web
interface, so set the following variables to use the compose
environment.  *PGGITDIR* names a clone of postgres.git, which the
scripts update and use to look up commit times.  Running the scripts
also requires gnuplot, and they write their data files and charts to the
current directory::

    PGHOST=localhost PGPORT=5433 PGUSER=buildbot PGPASSWORD=buildbot \
        BUILDBOTURL=http://localhost:8010 PGGITDIR=/path/to/postgres \
        sh tools/report-dbt2.sh
