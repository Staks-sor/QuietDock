# SPDX-License-Identifier: GPL-2.0-or-later
FROM ubuntu:24.04 AS tools
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends gcc libc6-dev erofs-utils tar
COPY probe.c /src/probe.c
RUN mkdir -p /payload/state && gcc -O2 -Wall -Wextra -Werror -s -static -o /payload/probe /src/probe.c && tar -C /payload -cf /probe.tar probe state

FROM ubuntu:26.04 AS packer
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends erofs-utils tar && rm -rf /var/lib/apt/lists/*

FROM rust:1.93-alpine AS agent
WORKDIR /agent
COPY agent/Cargo.toml agent/Cargo.lock ./
RUN mkdir -p src && touch src/main.rs && cargo fetch --locked
COPY agent/src ./src
RUN cargo test --locked --offline && cargo build --locked --offline --release

FROM ubuntu:24.04 AS guest
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    docker.io docker-compose-v2 containerd runc iptables iproute2 ca-certificates diffutils \
    curl e2fsprogs util-linux tini python3-minimal python3 kmod openssh-server && \
    rm -f /etc/ssh/ssh_host_* && \
    if ! command -v docker; then apt-get install -y --no-install-recommends docker-cli; fi && \
    docker compose version && dockerd --version && test -x /usr/bin/tini && \
    update-alternatives --set iptables /usr/sbin/iptables-legacy && \
    rm -rf /var/lib/apt/lists/* && mkdir -p /data /var/lib/docker /var/lib/containerd /work /etc/docker /opt/qd
COPY --from=tools /probe.tar /opt/qd/
COPY --from=agent /agent/target/release/qd-agent /opt/qd/qd-agent
COPY init compose.yaml sshd_config /opt/qd/
RUN chmod 755 /opt/qd/init
