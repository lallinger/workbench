# syntax=docker/dockerfile:1
FROM ubuntu:26.04

WORKDIR /root

COPY setup.sh .

# Installs and cleanup have to stay in this single RUN: files deleted in a later layer still ship with the image.
# GITHUB_TOKEN is optional (avoids GitHub API rate limits) and comes in as a build secret, so it never ends up
# in a layer or the image history: docker build --secret id=github_token,env=GITHUB_TOKEN .
RUN --mount=type=secret,id=github_token \
    GITHUB_TOKEN="$(cat /run/secrets/github_token 2>/dev/null || true)" WORKBENCH_CLEANUP=true ./setup.sh

# VOLUME [ "/var/run/docker.sock" ]
