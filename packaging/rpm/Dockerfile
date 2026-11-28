# Builds the agent RPM from an already built agent. Used by scripts/release/build-rpm.sh; the build runs with
# networking disabled. Same pinned base as EasyPatch's package builder (easypatch/agent/Installer/linux-packages).
FROM ubuntu:26.04@sha256:d66b366dac61b575bee2aef07e9c26e8070096fbe84a3d4d3eb0da069b5d76db

ARG DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends rpm=6.0.1-1build1 cpio=2.15+dfsg-2.1ubuntu0.1 \
 && rm -rf /var/lib/apt/lists/*
