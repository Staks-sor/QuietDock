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

FROM alpine:3.23 AS guest
RUN apk add --no-cache docker-engine docker-cli docker-cli-compose iptables-legacy \
    iproute2-minimal ca-certificates curl e2fsprogs e2fsprogs-extra mount umount blkid \
    bash tini kmod openssh-server openssh-keygen
RUN rm -f /etc/ssh/ssh_host_* && \
    for tool in iptables ip6tables; do \
        for suffix in '' -save -restore; do \
            test -x "/usr/sbin/$tool-legacy$suffix" && ln -sf "$tool-legacy$suffix" "/usr/sbin/$tool$suffix" || exit 1; \
        done; \
    done && \
    iptables --version | grep -q legacy && \
    mkdir -p /data /var/lib/docker /var/lib/containerd /work /etc/docker /opt/qd && \
    docker compose version && dockerd --version && command -v tini
COPY --from=tools /probe.tar /opt/qd/
COPY --from=agent /agent/target/release/qd-agent /opt/qd/qd-agent
COPY init compose.yaml sshd_config /opt/qd/
RUN chmod 755 /opt/qd/init
