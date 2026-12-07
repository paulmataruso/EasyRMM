# A Debian 12 machine that boots systemd, for the container test of the real install.sh flow (container_test.go).
# It has what a plain server image has: sshd, sudo, curl. The test makes the users and starts the machine itself.
FROM debian:12
ENV container=docker DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
    && apt-get install -y --no-install-recommends systemd systemd-sysv openssh-server sudo curl ca-certificates procps iproute2 \
    && rm -rf /var/lib/apt/lists/* \
    && ssh-keygen -A \
    && mkdir -p /run/sshd
STOPSIGNAL SIGRTMIN+3
CMD ["/lib/systemd/systemd"]
