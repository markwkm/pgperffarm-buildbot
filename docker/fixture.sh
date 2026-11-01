# Fixture commits shared by the docker test scripts.
# shellcheck disable=SC2034  # used by the sourcing scripts

# The pinned baseline of /poll-repo in the master image; keep in sync
# with the POLL_BASELINE build argument in docker/master/Dockerfile.
# It is the commit that the REL_19_BETA1 tag names, the first
# PostgreSQL 19 beta on the master branch, which includes the
# contrib/pg_plan_advice module.
BASELINE="4b0bf0788b066a4ca1d4f959566678e44ec93422"

# Consecutive commits on postgres.git master following the baseline:
# touches only contrib/xml2/, and must not trigger a polled build.
COMMIT_NONSRC="a77bdb11e6ba47f1a3e8363411b84c7f35f676e2"
# Touches src/bin/psql/ and src/test/regress/, and must trigger one.
COMMIT_SRC="d21604e17e491eef39626a2eff518b9731fefb91"
