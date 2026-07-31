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
build on each worker takes a while.  The git poller is disabled by
default so that starting the environment does not fetch all of
postgres.git; set *POLL_REPO* to enable polling a repository.  The
worker image's *WORKER_REF* build argument pins the pgperffarm-worker
revision being tested.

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
