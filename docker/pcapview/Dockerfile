# syntax=docker/dockerfile:1
#
# The packet viewer's image (ADR-0110): sharkd, Wireshark's JSON-RPC daemon, and
# nothing else. It dissects packets from endpoints, which are hostile bytes, so
# the compose file runs it with no network, a read-only root, no capabilities
# and the capture folder mounted read-only; the server alone talks to it,
# through a Unix socket. Build from the repository root:
#   docker build -f docker/pcapview/Dockerfile -t easyrmm-pcapview docker/pcapview
#
# Wireshark is licensed GPL-2.0-or-later. This image only runs its sharkd
# program and exchanges JSON with it over a socket; nothing of Wireshark is
# linked into or copied into EasyRMM. The notice and the offer of its source are
# in THIRD_PARTY_NOTICES.md. The Debian package comes from Debian's archive,
# which also serves its source (apt-get source wireshark).

ARG BASE_IMAGE=debian:bookworm-slim@sha256:734a72b3d6142a71993b4bc580ca01d8ca687f77a2c422d96a961d3376b179bc
FROM ${BASE_IMAGE}
ARG VERSION=dev
LABEL org.opencontainers.image.title="EasyRMM packet viewer" \
      org.opencontainers.image.description="sharkd (Wireshark) for the EasyRMM packet capture viewer" \
      org.opencontainers.image.source="https://github.com/paulmataruso/easyrmm" \
      org.opencontainers.image.licenses="GPL-2.0-or-later" \
      org.opencontainers.image.version="${VERSION}"
# The pinned base is a snapshot; the security fixes Debian has published since are applied, so the image passes the release's scan.
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends wireshark-common \
 && rm -rf /var/lib/apt/lists/* \
 # No setuid or setgid program stays: nothing here needs a privilege.
 && find / -xdev -perm /6000 -type f -exec chmod a-s {} + \
 && test -x /usr/bin/sharkd \
 && install -d -o 65532 -g 65532 -m 0770 /run/pcapview /captures
COPY entrypoint.sh /usr/local/bin/pcapview-entry
USER 65532:65532
ENV HOME=/tmp
ENTRYPOINT ["/usr/local/bin/pcapview-entry"]
