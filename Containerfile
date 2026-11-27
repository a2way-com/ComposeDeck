# PRoot environment for ComposeDeck.
#
# This is a normal Containerfile: Podman or Docker can build it directly.
# proot.sh also reads it and runs the same steps inside a pinned Debian
# rootfs with proot, for hosts without a container runtime.
#
# Refresh the rootfs by changing ROOTFS_URL and ROOTFS_SHA256 together.

ARG ROOTFS_URL=https://images.linuxcontainers.org/images/debian/trixie/amd64/default/20261118_05%3A24/rootfs.tar.xz
ARG ROOTFS_SHA256=93f62a2e324d1a7e8514a12738f48d1461fdf6bf07ff244846648ada5b1a783a

FROM debian:trixie

ENV DEBIAN_FRONTEND=noninteractive

# Package post-install scripts must not try to start services inside proot.
RUN printf '#!/bin/sh\nexit 101\n' > /usr/sbin/policy-rc.d \
    && chmod 755 /usr/sbin/policy-rc.d

RUN apt-get -o APT::Sandbox::User=root update \
    && apt-get -o APT::Sandbox::User=root install -y --no-install-recommends \
        build-essential \
        pkg-config \
        valac \
        libgtk-4-dev \
        libadwaita-1-dev \
        libjson-glib-dev \
        blueprint-compiler \
        git \
        less \
        xvfb \
        xauth \
        dbus \
    && rm -rf /var/lib/apt/lists/*

# proot can run as the host uid, which keeps D-Bus peer credentials valid,
# or as fake root for package management. The Debian rootfs has no uid 1000
# account, so add one without changing file ownership.
RUN grep -q '^builder:' /etc/passwd \
    || printf '%s\n' 'builder:x:1000:1000:ComposeDeck builder:/home/builder:/bin/bash' >> /etc/passwd
RUN grep -q '^builder:' /etc/group \
    || printf '%s\n' 'builder:x:1000:' >> /etc/group
RUN mkdir -p /home/builder \
    && chown -R 1000:1000 /home/builder

WORKDIR /work
CMD ["/bin/bash"]
