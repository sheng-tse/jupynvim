# The remote host of tests/container/remote/remote_matrix.sh: a Debian with an sshd, tmux and mosh, ps, a Python with a
# kernel (the server a notebook user works on has one; without it the editor says so in the row the screens are compared
# on), one user (jnv, key login only, no password) and nothing else. The editor, the plugin's library and backend, the key
# and the notebooks are copied in by the script; there is no network use at run time. sshd runs under `timeout` so the
# container ends by itself even when its script is killed before it can remove it. tests/container/remote/remote_lib.sh
# (rl_image) builds it from a context that holds this file and, at their places in the tree, tests/ci/provision.sh,
# tests/ci/environment.yml and tests/lib/outputs/make_gif.py (which this image does not use).
FROM debian:bookworm-slim
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8 LC_ALL=C.UTF-8
RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-server procps tmux mosh locales python3 python3-ipykernel \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /run/sshd \
    && useradd -m -s /bin/bash jnv \
    && usermod -p '*' jnv \
    && printf 'PasswordAuthentication no\nKbdInteractiveAuthentication no\nPermitRootLogin no\n' > /etc/ssh/sshd_config.d/10-jnv.conf \
    && install -d -o jnv -g jnv -m 700 /home/jnv/.ssh \
    && install -d -o jnv -g jnv -m 755 /home/jnv/.local/bin /home/jnv/nb /home/jnv/rm /home/jnv/jupynvim /opt/nvim \
    && chown -R jnv:jnv /home/jnv
EXPOSE 22
CMD ["timeout", "3600", "/usr/sbin/sshd", "-D", "-e"]
