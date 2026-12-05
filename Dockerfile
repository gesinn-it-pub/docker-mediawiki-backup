FROM golang:1.27@sha256:6c84d962396dfb090cedb41e7ec9e9f979888641bb159a317a2bcb11c4f99bd5 AS builder
COPY ./backup-service /build
WORKDIR /build
RUN go build .


# restic from its official image instead of the (old) distribution package. Renovate keeps this line current.
FROM restic/restic:0.19.1@sha256:136600b6ff6843d61d355f7f71f460a166429f35de6fd11b568fece3c9a4d510 AS restic


FROM mariadb:11.4@sha256:221c31c85c2243416cd7067326bc803694243bcf1d1edd3e655bee3e3124a476

RUN apt update && \
    apt install bzip2 curl -y && \
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg | dd of=/usr/share/keyrings/githubcli-archive-keyring.gpg && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" | tee /etc/apt/sources.list.d/github-cli.list > /dev/null && \
    apt update && \
    apt install gh -y && \
    rm -rf /var/lib/apt/lists/*

COPY create create-logs restore repair /usr/local/bin/

COPY --from=builder /build/docker-mediawiki-backup /usr/local/bin/
COPY --from=restic /usr/bin/restic /usr/local/bin/restic

# mariadb 11 images no longer ship the mysql* command names the scripts use (symlinked below) and their client
# requires TLS with a verified certificate by default, which fails against wiki databases without TLS or with
# self-signed certificates. The image therefore keeps the behaviour of earlier versions (no TLS by default);
# mount a client config file to require it, see the README.
RUN chmod +x /usr/local/bin/* && \
    ln -s /usr/local/bin/create /usr/local/bin/backup && \
    mkdir /backup && \
    ln -s "$(command -v mariadb)" /usr/local/bin/mysql && \
    ln -s "$(command -v mariadb-dump)" /usr/local/bin/mysqldump && \
    ln -s "$(command -v mariadb-check)" /usr/local/bin/mysqlcheck && \
    printf '%s\n' '[client]' 'skip-ssl' > /etc/mysql/conf.d/backup-client.cnf && \
    restic version

ENV MEDIAWIKI_BACKUP_VERSION=2.8.0

ENTRYPOINT [ "" ]
