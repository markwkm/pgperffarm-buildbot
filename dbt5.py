"""
These are DBT-5 specific testing steps.
"""

from buildbot.plugins import steps, util

import general
import postgres

CMD = "%(prop:builddir)s/../test/dbt5.conf | tail -n 1 | cut -d '=' -f 2"

CUSTOMERS = f"$(grep -i ^customers {CMD})"
DURATION = f"$(grep -i ^duration {CMD})"
PARALLELISM = f"$(grep -i ^parallelism {CMD})"
USERS = f"$(grep -i ^users {CMD})"
# Fall back to the kit's default of 300 days when the worker's test
# configuration does not set initial_trade_days.
TRADE_DAYS = f"$(grep -i ^initial_trade_days {CMD} | grep . || echo 300)"
RAMPUP = f"$(( ($(grep -i ^rampup {CMD})  * 1000) / {USERS} ))"

DBT5PROPERTIES = [
        util.IntParameter(
            name="customers",
            label="Customers",
            default=1000,
            required=True,
            ),
        util.IntParameter(
            name="duration",
            label="Steady state duration in seconds",
            default=120,
            required=True,
            ),
        util.IntParameter(
            name="connection_delay",
            label="Seconds between starting users",
            default=1,
            required=True,
            ),
        util.IntParameter(
            name="initial_trade_days",
            label="Days of initial trades",
            default=300,
            required=True,
            ),
        util.IntParameter(
            name="parallelism",
            label="Limit data loading parallelism",
            default=20,
            required=True,
            ),
        util.IntParameter(
            name="users",
            label="Users",
            default=1,
            required=True,
            ),
        ] + \
        general.PROPERTIES

DBT5STEPS = general.CLEANUP + \
        [steps.Git(
            name="Clone DBT-5",
            repourl='https://github.com/osdldbt/dbt5.git',
            mode='full',
            method='fresh',
            workdir='dbt5',
            branch='main',
            alwaysUseLatest=True,
            haltOnFailure=True,
            )] + \
        general.patchdbt('dbt5') + \
        postgres.PGINSTALL + \
        [steps.Configure(
            name="Configure DBT-5",
            command=[
                'cmake',
                '-H.',
                '-Bbuilds/release',
                '-DCMAKE_INSTALL_PREFIX=/usr',
                ],
            workdir='dbt5',
            haltOnFailure=True,
            )] + \
        [steps.Compile(
            name="Build DBT-5",
            command=['make'],
            workdir='dbt5/builds/release',
            env={'PATH': util.Interpolate(
                "%(prop:builddir)s/usr/bin:${PATH}")},
            haltOnFailure=True,
            )] + \
        [steps.Compile(
            name="Install DBT-5",
            command=['make', 'install'],
            workdir='dbt5/builds/release',
            env={'DESTDIR': util.Interpolate(
                "%(prop:builddir)s")},
            haltOnFailure=True,
            )] + \
        [steps.Compile(
            name="Build & Install DBT-5 C stored functions",
            command=['make', 'install'],
            workdir='dbt5/storedproc/pgsql/c',
            env={'PATH': util.Interpolate(
                "%(prop:builddir)s/usr/bin:${PATH}")},
            haltOnFailure=True,
            )] + \
        postgres.PGINITDB + \
        postgres.PGSTART + \
        [steps.ShellCommand(
            name="Build database",
            doStepIf=general.IsNotForceScheduler,
            command=[
                '/bin/sh', '-c',
                util.Interpolate(
                    "dbt5 build "
                    "-l CUSTOM "
                    f"--parallelism {PARALLELISM} "
                    f"-t {CUSTOMERS} "
                    f"-w {TRADE_DAYS} "
                    "--tpcetools=%(prop:builddir)s/../egen "
                    "pgsql"
                    ),
                ],
            env={
                'APPDIR': util.Interpolate("%(prop:builddir)s"),
                'PATH': util.Interpolate("%(prop:builddir)s/usr/bin:${PATH}"),
                'PGDATABASE': 'postgres',
                },
            workdir='load',
            timeout=None,
            haltOnFailure=True,
            )] + \
        [steps.ShellCommand(
            name="Build database (force)",
            doStepIf=general.IsForceScheduler,
            command=[
                '/bin/sh', '-c',
                util.Interpolate(
                    "dbt5 build "
                    "-l CUSTOM "
                    "--parallelism=%(prop:parallelism)s "
                    "-t %(prop:customers)s "
                    "-w %(prop:initial_trade_days)s "
                    "--tpcetools=%(prop:builddir)s/../egen "
                    "pgsql"
                    ),
                ],
            env={
                'APPDIR': util.Interpolate("%(prop:builddir)s"),
                'PATH': util.Interpolate("%(prop:builddir)s/usr/bin:${PATH}"),
                'PGDATABASE': 'postgres',
                },
            workdir='load',
            timeout=None,
            haltOnFailure=True,
            )] + \
        [steps.ShellCommand(
            name="drop pl/pgsql functions",
            command=['dbt5', 'pgsql-drop-stored-procs', '-d', 'dbt5'],
            env={'PATH': util.Interpolate(
                "%(prop:builddir)s/usr/bin:${PATH}")},
            haltOnFailure=True,
            )] + \
        [steps.ShellCommand(
            name="(hack) load pl/c functions",
            command=[
                'dbt5', 'pgsql-load-stored-procs',
                '-t', 'c',
                '-d', 'dbt5',
                '-i', '../usr/share/postgresql',
                ],
            env={
                'PATH': util.Interpolate("%(prop:builddir)s/usr/bin:${PATH}"),
                },
            haltOnFailure=True,
            )] + \
        [steps.ShellCommand(
            name="Performance test",
            doStepIf=general.IsNotForceScheduler,
            command=[
                '/bin/sh', '-c',
                util.Interpolate(
                    "dbt5 run "
                    "--stats "
                    "--tpcetools=%(prop:builddir)s/../egen "
                    f"-c {CUSTOMERS} "
                    f"-d {DURATION} "
                    f"-s {RAMPUP} "
                    f"-t {CUSTOMERS} "
                    f"-u {USERS} "
                    f"-w {TRADE_DAYS} "
                    "pgsql %(prop:builddir)s/results"
                    ),
                ],
            timeout=None,
            env={
                'PATH': util.Interpolate("%(prop:builddir)s/usr/bin:${PATH}"),
                'PGHOST': '/tmp',
                 },
            haltOnFailure=True,
            )] + \
        [steps.ShellCommand(
            name="Performance test (force)",
            doStepIf=general.IsForceScheduler,
            command=[
                '/bin/sh', '-c',
                util.Interpolate(
                    "dbt5 run "
                    "--stats "
                    "--tpcetools=%(prop:builddir)s/../egen "
                    "-c %(prop:customers)s "
                    "-d %(prop:duration)s "
                    "-s $(( %(prop:connection_delay)s * 1000 )) "
                    "-t %(prop:customers)s "
                    "-u %(prop:users)s "
                    "-w %(prop:initial_trade_days)s "
                    "pgsql %(prop:builddir)s/results"
                    ),
                ],
            timeout=None,
            env={
                'PATH': util.Interpolate("%(prop:builddir)s/usr/bin:${PATH}"),
                'PGHOST': '/tmp',
                 },
            haltOnFailure=True,
            )] + \
        postgres.PGSTOP + \
        [steps.ShellCommand(
            name="DBT-5 Summary",
            command=[
                'cat',
                util.Interpolate("%(prop:builddir)s/results/summary.rst"),
                ],
        )] + \
        general.STATS_SYSTEM + \
        general.STATS_OLTP
