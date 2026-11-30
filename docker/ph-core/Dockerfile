# Builder is pinned by its multi-architecture OCI index digest.
FROM rust:1.95-slim-trixie@sha256:e14e87345b4d5964ddcc3491d27ee046a0f23820f340c3c1e24da6880141f7c0 AS build

WORKDIR /src
ENV CARGO_BUILD_JOBS=4

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        build-essential \
        clang \
        lld \
        libssl-dev \
        pkg-config \
    && rm -rf /var/lib/apt/lists/*

COPY . .

RUN cargo build --locked --release \
    -p helios-hfs --bin hfs \
    -p helios-hts --bin hts

FROM debian:13.7-slim@sha256:a72b4433de1cf7d6bae0c4cee74d0547f58601a643b3375f070c51600d63b6b2

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        bash \
        ca-certificates \
        curl \
        gawk \
        jq \
        lsof \
        openssl \
        perl \
        python3 \
        tar \
        unzip \
        util-linux \
        zlib1g \
        zstd \
    && rm -rf /var/lib/apt/lists/*

RUN mkdir -p \
        /app/scripts \
        /app/data \
        /app/crates/hts/terminology-data \
        /data \
        /home/runner \
        /inputs \
        /var/cache/hfs-ph-core \
    && chown -R 1000:1000 /data /home/runner /var/cache/hfs-ph-core

COPY --from=build --chown=1000:1000 /src/target/release/hfs /usr/local/bin/hfs
COPY --from=build --chown=1000:1000 /src/target/release/hts /usr/local/bin/hts
COPY --from=build --chown=1000:1000 /src/data/ /app/data/
COPY --from=build --chown=1000:1000 /src/crates/hts/terminology-data/ /app/crates/hts/terminology-data/
COPY --chown=1000:1000 scripts/run.sh /app/scripts/run.sh
COPY --chown=1000:1000 scripts/snomed-gps-to-hts-package.py /app/scripts/snomed-gps-to-hts-package.py
COPY --chown=1000:1000 scripts/icd10-claml-to-hts-package.py /app/scripts/icd10-claml-to-hts-package.py

ENV HOME=/home/runner \
    HFS_BUILD_PROFILE=prebuilt \
    HFS_BIN_DIR=/usr/local/bin

WORKDIR /app
USER 1000:1000

VOLUME /data
EXPOSE 8080 8090
ENTRYPOINT ["/app/scripts/run.sh"]
