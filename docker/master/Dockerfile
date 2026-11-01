FROM python:3.12-slim-bookworm

# git is needed by the buildbot git poller.
RUN apt-get update \
        && apt-get install -y --no-install-recommends git \
        && rm -rf /var/lib/apt/lists/*

RUN useradd --create-home buildbot

# Bake a clone of postgres.git pinned to a baseline commit, by default
# the REL_19_BETA1 commit on the master branch, for exercising the git
# poller.  Tests advance refs/heads/master through
# commits that are already in the pack, so no network access is needed
# at test time.  See docker/test-poller.sh.
ARG POSTGRES_REPO=https://github.com/postgres/postgres.git
ARG POLL_BASELINE=4b0bf0788b066a4ca1d4f959566678e44ec93422
RUN git clone --bare --single-branch --branch master --no-tags \
                "${POSTGRES_REPO}" /poll-repo \
        && git -C /poll-repo update-ref refs/heads/master \
                "${POLL_BASELINE}" \
        && chown -R buildbot:buildbot /poll-repo

WORKDIR /home/buildbot/master

# psycopg2 is the driver for the master's PostgreSQL database.
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt psycopg2-binary

COPY buildbot.tac master.cfg general.py postgres.py dbt2.py dbt3.py \
     dbt5.py dbt7.py ./
COPY docker/master/settings.py ./
COPY docker/master/entrypoint.sh /usr/local/bin/entrypoint.sh

RUN chown -R buildbot:buildbot /home/buildbot/master

USER buildbot

EXPOSE 8010 8031 9989

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
