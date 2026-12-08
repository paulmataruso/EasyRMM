# A Rocky Linux 9 machine that boots systemd, for the container test of the real install.sh flow (container_test.go).
# It has what a plain server image has: sshd, sudo, curl. The test makes the users and starts the machine itself.
FROM rockylinux:9
ENV container=docker
RUN dnf -y install systemd openssh-server sudo curl-minimal procps-ng iproute \
    && dnf clean all \
    && ssh-keygen -A \
    && systemctl enable sshd
STOPSIGNAL SIGRTMIN+3
CMD ["/usr/sbin/init"]
