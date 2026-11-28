# The Linux host of tests/container/remote/tmux_versions.sh: a distribution (ARG BASE) with its own tmux, the suite's
# pinned tools and Neovim 0.12.6, so that the screens of the suite run inside a tmux that is not the 3.5a of the kernel
# environment. tests/container/remote/remote_lib.sh (rl_image) builds it from a context that holds this file and, at their
# places in the tree, tests/ci/provision.sh, tests/ci/environment.yml and tests/lib/outputs/make_gif.py.
#
#   BASE=ubuntu:22.04       tmux 3.2a
#   BASE=debian:bookworm-slim   tmux 3.3a
#
# The network is used here, at build time, and never by a container that runs from the image.
ARG BASE=ubuntu:22.04
FROM ${BASE}
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 LC_ALL=C.UTF-8
COPY tests/ci/provision.sh /opt/jnvsrc/tests/ci/provision.sh
COPY tests/ci/environment.yml /opt/jnvsrc/tests/ci/environment.yml
COPY tests/lib/outputs/make_gif.py /opt/jnvsrc/tests/lib/outputs/make_gif.py
# The distribution's tmux and python3, what provision.sh downloads with (ca-certificates, curl, bzip2: micromamba's
# packages are .tar.bz2 as well as .conda), git, a locale, ps, a C compiler (provision.sh builds the Python parser of
# the treesitter fixtures), and the packages provision.sh itself installs on a Linux runner (its LINUX_PACKAGES line is
# read from the copy above, so the two cannot differ).
RUN apt-get update \
    && eval "$(grep '^LINUX_PACKAGES=' /opt/jnvsrc/tests/ci/provision.sh)" \
    && apt-get install -y --no-install-recommends tmux python3 ca-certificates curl bzip2 git locales procps gcc libc6-dev $LINUX_PACKAGES \
    && rm -rf /var/lib/apt/lists/*
# provision.sh asks sudo only for packages that are missing; everything it needs is installed above, and the stand-in
# keeps a call that did ask from stopping on a missing command
RUN printf '#!/bin/sh\nexec env "$@"\n' > /usr/local/bin/sudo && chmod 755 /usr/local/bin/sudo \
    && useradd -m -s /bin/bash jnv \
    && install -d -o jnv -g jnv /opt/jnvci /home/jnv/jupynvim
# A folder that holds only a link to the distribution's tmux: first on PATH, it puts that tmux before the 3.5a of the
# kernel environment (/opt/jnvci/env/bin), which provision.sh puts on the suite's PATH, and nothing else of the folder.
RUN mkdir -p /opt/distro-tmux && ln -s /usr/bin/tmux /opt/distro-tmux/tmux
# provision.sh ends with `cargo --version` (the suite builds Rust); nothing is built in this container, so the stand-in
# exists for that step only and is not on the PATH of the container that runs
RUN mkdir -p /opt/provision-stub \
    && printf '#!/bin/sh\necho "cargo (a stand-in for the provisioning step: this container builds nothing)"\n' > /opt/provision-stub/cargo \
    && chmod 755 /opt/provision-stub/cargo
USER jnv
WORKDIR /home/jnv
# the suite's kernel environment, Neovim 0.12.6 and the treesitter parser, in /opt/jnvci (what run_suite.sh puts on PATH)
RUN PATH="/opt/provision-stub:$PATH" JNV_CI_CACHE=/opt/jnvci bash /opt/jnvsrc/tests/ci/provision.sh
