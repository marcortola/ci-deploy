# A disposable deploy target: Docker-in-Docker with sshd. Kamal reaches it over SSH like a server.
FROM docker:29-dind@sha256:2e5afaf0dca61bfd7da2939d4d446772b9fdcd2f9da0d18a4613d4a454dfb30c
RUN apk add --no-cache openssh-server socat \
    && ssh-keygen -A \
    && sed -i 's/^root:!/root:*/' /etc/shadow \
    && mkdir -p /root/.ssh && chmod 700 /root/.ssh \
    && printf 'PermitRootLogin prohibit-password\nPasswordAuthentication no\n' >> /etc/ssh/sshd_config
COPY entrypoint.sh /usr/local/bin/it-entrypoint
ENV DOCKER_TLS_CERTDIR=""
ENTRYPOINT ["it-entrypoint"]
