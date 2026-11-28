# The remote host of tests/container/remote/remote_container.sh: a Debian with
# an sshd and ps, one user (jnv, key login only, no password), and nothing
# else. The backend, the key and the notebooks are copied in by the script.
# sshd runs under `timeout` so the container ends by itself even when its
# script is killed before it can remove it.
FROM debian:bookworm-slim
RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-server procps \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /run/sshd \
    && useradd -m -s /bin/bash jnv \
    && usermod -p '*' jnv \
    && install -d -o jnv -g jnv -m 700 /home/jnv/.ssh \
    && install -d -o jnv -g jnv -m 755 /home/jnv/.local/bin /home/jnv/nb \
    && chown -R jnv:jnv /home/jnv
EXPOSE 22
CMD ["timeout", "1200", "/usr/sbin/sshd", "-D", "-e"]
