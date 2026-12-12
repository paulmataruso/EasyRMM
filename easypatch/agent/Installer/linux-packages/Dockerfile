# Builds the EasyPatch agent .deb and .rpm packages from an already published agent. Used by
# scripts/build-linux-packages.sh; the build itself runs with networking disabled.
# The base image is pinned by digest and rpm and cpio by version.
FROM ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd

ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends rpm=6.0.1-1build1 cpio=2.15+dfsg-2.1ubuntu0.1 \
 && rm -rf /var/lib/apt/lists/*
