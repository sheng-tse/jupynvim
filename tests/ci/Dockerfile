# A clean Ubuntu with what a GitHub-hosted ubuntu-24.04 runner has before the
# workflow starts: the user `runner` with passwordless sudo, git, curl, a C
# compiler and Rust stable (dtolnay/rust-toolchain does that on the runner). It
# has less than a runner, not more: no python3, no tmux, no Neovim, no ssh and no
# fonts, so the first container run has to provision all of them.
# tests/ci/container.sh uses it.
FROM ubuntu:24.04
RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential ca-certificates curl git perl procps sudo xz-utils \
    && rm -rf /var/lib/apt/lists/*
RUN useradd -m -s /bin/bash runner && echo 'runner ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/runner
USER runner
WORKDIR /home/runner
RUN curl -fsSL https://sh.rustup.rs -o rustup.sh && sh rustup.sh -y --profile minimal --default-toolchain stable && rm -f rustup.sh
# Owned by runner, so the named volumes mounted here are too.
RUN mkdir -p work/_temp work/jupynvim/jupynvim/core/target .cargo/registry .cargo/git .cache/jupynvim-ci
ENV PATH=/home/runner/.cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LANG=C.UTF-8
