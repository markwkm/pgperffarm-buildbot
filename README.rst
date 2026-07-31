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

These settings are optional:

*POLL_REPO*
    The repository that the git poller watches.  The default is
    https://github.com/postgres/postgres.git.  An empty string disables
    polling, so tests run only when they are forced.

*BUILDBOT_NET_USAGE_DATA*
    The level of anonymous usage data that the Buildbot master reports
    to the Buildbot project, passed to Buildbot's *buildbotNetUsageData*
    option.  The default is ``'basic'``.  ``None`` disables reporting.

The Buildbot master polls the repository named by *POLL_REPO* every 300
seconds.  For each new commit on the master branch or on a stable branch
(``REL_*_STABLE``) that changes a file under ``src/``, it starts each
test on every worker listed for it in *BUILDERS*.  Workers connect to
the Buildbot master on port 9989, and each worker is set up from the
`pgperffarm-worker <https://github.com/PGPerfFarm/pgperffarm-worker>`_
repository.

Check the configuration, create or upgrade the database, and start the
Buildbot master from the top directory of the clone::

    buildbot checkconfig .
    buildbot upgrade-master .
    buildbot start .

Run ``buildbot upgrade-master`` again after upgrading Buildbot.  The tac
file in the repository sets the Buildbot master's base directory to the
clone, so the Buildbot master writes its log file, ``twistd.log``,
there.  To stop the Buildbot master, run ``buildbot stop .``.

-----------
Development
-----------

``DEVELOPING.rst`` describes the Docker Compose environment used to
test changes to the Buildbot configuration and to develop tools that
work with a Buildbot master.
