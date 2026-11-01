PostgreSQL(R) Performance Farm Buildbot
=======================================

The PostgreSQL(R) Performance Farm Buildbot project's goal is for managing the
execution of performance tests.

The goals of this project include:

1. Automatically initiate tests on changes only to PostgreSQL(R) code changes
2. Queue up tests on previous code changes
3. Re-run tests
4. Submit patches directly to Buildbot for testing
5. Allow Buildbot worker specific test parameters

----------------------------
Setting up a Buildbot master
----------------------------

The Buildbot master runs from the top directory of a clone of this
repository.  Install the Python packages it needs::

    pip install -r requirements.txt

Copy ``settings.py.sample`` to ``settings.py`` and edit it.  The
Buildbot master configuration reads these settings from it:

*ADMINS*
    A dictionary of web interface login names and their passwords.
    Every user listed can force builds.

*BUILDERS*
    A dictionary that maps each test to run, ``dbt2``, ``dbt3``,
    ``dbt5``, or ``dbt7``, to the list of the names of the workers that
    run it.

*WORKERS*
    The workers that may connect, each a ``worker.Worker`` with the
    worker's name and password.  Keep ``max_builds=1``, because two
    builds on the same worker would use the same PostgreSQL port and
    socket.

*BUILDBOT_URL*
    The URL of the web interface as users reach it.

*WWW_PORT*
    The port that the web interface listens on.

*DB_URL*
    The SQLAlchemy address of the database that the Buildbot master
    stores its state in.  The sample uses an SQLite file.  The report
    scripts and the ``--only-missing`` option of
    ``tools/force-tests-rpc.py`` read results from a PostgreSQL database
    named *perffarm*, so a Buildbot master that records results for them
    needs an address such as
    ``postgresql+psycopg2://buildbot:password@localhost/perffarm``.
    Install the psycopg2 package for it, and name the driver in the
    address, because SQLAlchemy 2.1 loads psycopg 3 for a plain
    ``postgresql://`` address.

    The Buildbot master stores step logs in this database uncompressed,
    so that the text of a log can be read with SQL.  Logs that an
    earlier configuration stored compressed stay compressed.
    ``buildbot cleanupdb --force`` rewrites every log uncompressed and
    then runs ``VACUUM FULL`` on the table that holds them, which locks
    that table until the command finishes.

These settings are optional:

*POLL_REPO*
    The repository that the git poller watches.  The default is
    https://github.com/postgres/postgres.git.  An empty string disables
    polling, so tests run only when they are forced.

*POLL_INTERVAL*
    The number of seconds between polls.  The default is 300.

*BUILDBOT_NET_USAGE_DATA*
    The level of anonymous usage data that the Buildbot master reports
    to the Buildbot project, passed to Buildbot's *buildbotNetUsageData*
    option.  The default is ``'basic'``.  ``None`` disables reporting.

*TRY_USERS*
    A list of ``(user, password)`` tuples for the users who may submit
    patches with ``buildbot try``.  The Buildbot master creates the try
    scheduler only when this setting is defined and not empty.

*TRY_PORT*
    The port that the try scheduler listens on.  The default is 8031.

The Buildbot master polls the repository named by *POLL_REPO* at the
interval set by *POLL_INTERVAL*.  For each new commit on the master
branch or on a stable branch (``REL_*_STABLE``) that changes a file
under ``src/``, it starts each test on every worker listed for it in
*BUILDERS*.  Workers connect to the Buildbot master on port 9989, and
each worker is set up from the `pgperffarm-worker
<https://github.com/PGPerfFarm/pgperffarm-worker>`_ repository.

Check the configuration, create or upgrade the database, and start the
Buildbot master from the top directory of the clone::

    buildbot checkconfig .
    buildbot upgrade-master .
    buildbot start .

Run ``buildbot upgrade-master`` again after upgrading Buildbot.  The tac
file in the repository sets the Buildbot master's base directory to the
clone, so the Buildbot master writes its log file, ``twistd.log``,
there.  To stop the Buildbot master, run ``buildbot stop .``.

--------------------------------------
Initiating tests from the command line
--------------------------------------

The force schedulers can be driven over the JSON-RPC API with
``tools/force-tests-rpc.py``.  It walks a PostgreSQL git repository
and queues a build for each commit that touches ``src/``, so tests can
be queued against a series of commits, one branch at a time.  Run it
from inside a clone of postgres.git::

    git clone --bare https://github.com/postgres/postgres.git
    cd postgres.git
    /path/to/pgperffarm-buildbot/tools/force-tests-rpc.py \
        --buildbot http://localhost:8010 \
        --user admin@example.com \
        --branch master \
        --limit 1 \
        --test dbt2 \
        --worker worker1

The script prompts for the Buildbot login secret before queueing.
Repeat ``--branch``, ``--test``, and ``--worker`` to cover more
combinations; omitting ``--worker`` queues tests on every registered
worker.  Use ``--dry-run`` to preview what would be queued, and
``--only-missing`` to skip commits that already have a successful
result recorded in the perffarm database (requires ``psql`` access to
it).

--------------------------
Submitting a patch to test
--------------------------

Each test's force dialog accepts three optional file uploads:
PostgreSQL configuration overrides, a patch to apply to PostgreSQL,
and a patch to apply to the DBT kit.  The patches must be base64
encoded::

    base64 fix.patch > fix.patch.b64

In the web interface, open the builder for the wanted test and worker
combination (e.g. ``dbt2-worker1``), press the force button, and
upload the encoded patch in the appropriate field.

The force parameters can also be supplied through the JSON-RPC API.
Log in first to get a session cookie, then POST a force request with
the patch inline (``tr`` strips the newlines that JSON strings cannot
carry)::

    curl -s -c cookies.txt -u admin@example.com \
        http://localhost:8010/auth/login
    curl -s -b cookies.txt -H 'Content-Type: application/json' \
        --data @- \
        http://localhost:8010/api/v2/forceschedulers/run-dbt2-worker1 \
        <<EOF
    {"jsonrpc": "2.0", "method": "force", "id": 1, "params": {
        "reason": "testing fix.patch",
        "warehouses": 1,
        "duration": 120,
        "connection_delay": 1,
        "connections_per_processor": 1,
        "parallelism": 20,
        "terminal_limit": 1000,
        "postgresql.patch": "$(base64 fix.patch | tr -d '\n')"}}
    EOF

------------------------------------
Submitting a patch with buildbot try
------------------------------------

When the Buildbot master enables it with *TRY_USERS* (see
``settings.py.sample``), Buildbot's own try command can submit a plain,
unencoded PostgreSQL patch, which the source step applies to the
requested revision during checkout.  The try client is part of Buildbot
itself, so on the submitting machine::

    pip install buildbot

Any unified diff can be submitted directly.  Pick the test and
worker with ``--builder``, which may be repeated::

    git diff > fix.patch
    buildbot try --connect=pb --master=<buildbot-master>:8031 \
        --username=developer --passwd=password \
        --who=developer \
        --repository=https://github.com/postgres/postgres.git \
        --branch=master --baserev=<commit> \
        --diff=fix.patch --patchlevel=1 \
        --builder=dbt2-worker1

Alternatively, run from inside a PostgreSQL working tree with
``--vc=git`` and try works out the branch, base revision, and diff
from the uncommitted changes by itself::

    buildbot try --connect=pb --master=<buildbot-master>:8031 \
        --username=developer --passwd=password \
        --who=developer \
        --repository=https://github.com/postgres/postgres.git \
        --vc=git \
        --builder=dbt2-worker1

Either way, the base revision must exist in the repository the
workers clone from, so base local work on a pushed PostgreSQL
commit.  ``--get-builder-names`` lists the builders that accept try
jobs, and ``--wait`` keeps the client attached until the build
finishes.

A try build reads its test parameters from the worker's test
configuration files, like a polled build, and the patch applies
only to PostgreSQL, not to the DBT kit.  To also patch the DBT kit
or change PostgreSQL configuration parameters, use the force
schedulers described in the previous section.

------------------
Generating reports
------------------

The scripts ``tools/report-dbt2.sh``, ``tools/report-dbt3.sh``,
``tools/report-dbt5.sh``, and ``tools/report-dbt7.sh`` chart the results
of each test over time.  Each script queries the Buildbot master's
*perffarm* database for the most recent successful build of every
combination of worker, branch, revision, and scale factor, and skips
builds that carried a PostgreSQL or DBT kit patch.  The query reads each
build's results and, when the build has no scale factor property, its
scale factor from the step logs that the database stores.  The script
then looks up the commit time of each revision in a clone of
postgres.git, and writes one PNG chart per worker and scale factor, with
one line per branch.

The query reads the log text with SQL, so the scripts require the logs
to be stored uncompressed, as for ``tools/etl.sh``.  A script stops with
an error if a log that it reads is compressed.

The scripts run ``psql -d perffarm`` with the libpq connection
defaults, so set the standard libpq environment variables, such as
*PGHOST* and *PGUSER*, to reach the database.  One more variable
applies:

*PGGITDIR*
    A clone of postgres.git, which the scripts update before they look
    up commit times.

Running the scripts also requires gnuplot.  They write their data files
and charts to the current directory::

    PGHOST=perffarm.example.com PGGITDIR=/path/to/postgres \
        sh tools/report-dbt2.sh

--------------------------
Loading the data warehouse
--------------------------

The script ``tools/etl.sh`` copies the results that the Buildbot master
records into a separate PostgreSQL database that is organized as a star
schema.  The fact tables hold the measurements, and the dimension tables
hold the workers, branches, commits, dates, build kinds, and test
parameters that describe them.  The schema loads DBT-2 and DBT-5
results so far:

*fact_build*
    One row for each finished build of any test, with its result and
    its run time.

*fact_dbt2_result*
    One row for each DBT-2 build with a summary, with its throughput in
    new-order transactions per minute.

*fact_dbt2_transaction*
    One row for each transaction type in each DBT-2 summary, with its
    share of the transaction mix, its average and 90th percentile
    response times, and its rollbacks.

*fact_dbt5_result*
    One row for each DBT-5 build with a summary, with its throughput in
    Trade Result transactions per second, its ramp-up time, its
    measurement interval, and the number of transactions that it
    completed in that interval.

*fact_dbt5_transaction*
    One row for each transaction type in each DBT-5 summary, with its
    minimum, average, 90th percentile, and maximum response times, its
    count and share of the transaction mix, and its rollbacks, warnings,
    and invalid results.

*dim_dbt5_config*
    The number of customers and users of each DBT-5 build.  Only forced
    builds record the number of initial trade days, so it is empty for
    polled builds and try builds.

*dim_build_kind*
    Whether a build was started by the poller, by a force scheduler, or
    by ``buildbot try``, and whether it applied a PostgreSQL patch, a DBT
    kit patch, or custom PostgreSQL settings.  The warehouse keeps
    patched builds, so their results can be compared with unpatched
    builds of the same commit.

*dbt2_latest_unpatched*
    A view of the most recent successful unpatched DBT-2 result for every
    combination of worker, branch, commit, and number of warehouses,
    which are the results that ``tools/report-dbt2.sh`` charts.

*dbt5_latest_unpatched*
    The same view for DBT-5 results, for every combination of worker,
    branch, commit, and number of customers.

Create the warehouse database, normally in the same PostgreSQL instance
as the Buildbot database, and apply the schema once::

    createdb perffarm_warehouse
    psql -d perffarm_warehouse -f warehouse/schema.sql

Each run of the script loads the builds that finished since the
previous run, so it can be run at any interval, for example from cron.
A build that is still running is loaded by a later run.  A run that
starts while another run is loading waits for it to finish.  The script
reads the log text from the Buildbot database with SQL, so it requires
the logs to be stored uncompressed, and it stops with an error if a log
that it needs is compressed.

The script runs ``psql`` with the libpq connection defaults, so set the
standard libpq environment variables, such as *PGHOST* and *PGUSER*, to
reach the databases.  These variables also apply:

*SOURCEDB*
    The Buildbot database, as a database name or a libpq connection
    string.  The default is *perffarm*.

*WAREHOUSEDB*
    The warehouse database, as a database name or a libpq connection
    string.  The default is *perffarm_warehouse*.

*PGGITDIR*
    A clone of postgres.git, in which the script looks up the commit
    time of each revision.  The default is ``/usr/local/src/postgres``.
    The script does not update the clone.  A commit that the clone does
    not contain gets no commit time, and a later run adds it after the
    clone has been updated.

For example::

    PGHOST=perffarm.example.com PGGITDIR=/path/to/postgres \
        sh tools/etl.sh

-----------
Development
-----------

``DEVELOPING.rst`` describes the Docker Compose environment used to
test changes to the Buildbot configuration and to develop tools that
work with a Buildbot master.
