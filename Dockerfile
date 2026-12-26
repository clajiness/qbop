ARG BASE_IMAGE=ruby:4.0.10-slim
FROM ${BASE_IMAGE} AS base

WORKDIR /opt/qbop
ENV BUNDLE_WITHOUT=development:test

RUN apt-get update -o APT::Update::Error-Mode=any \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates libstdc++6 natpmpc wireguard-tools dnsutils \
    && rm -rf /var/lib/apt/lists/*

FROM base AS gems
RUN apt-get update -o APT::Update::Error-Mode=any \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        build-essential libssl-dev pkg-config \
    && rm -rf /var/lib/apt/lists/*
COPY Gemfile Gemfile.lock ./
RUN BUNDLE_FROZEN=true bundle install && rm -rf /usr/local/bundle/cache

FROM base AS runtime
ENV BUNDLE_FROZEN=true
RUN groupadd -g 1234 qbop && useradd -m -u 1234 -g 1234 qbop
COPY --from=gems /usr/local/bundle/ /usr/local/bundle/

COPY Gemfile Gemfile.lock /opt/qbop/
COPY config.ru Rakefile /opt/qbop/
COPY config/ /opt/qbop/config/
COPY db/ /opt/qbop/db/
COPY framework/ /opt/qbop/framework/
COPY jobs/ /opt/qbop/jobs/
COPY licenses/ /opt/qbop/licenses/
COPY models/ /opt/qbop/models/
COPY public/ /opt/qbop/public/
COPY service/ /opt/qbop/service/
COPY views/ /opt/qbop/views/

RUN chmod -R a=rX,u+w /opt/qbop \
    && chmod -R go-w /usr/local/bundle \
    && chmod 0755 /usr/local/bundle \
    && chmod 0555 /opt/qbop/config/container-entrypoint.sh \
    && install -d -m 0700 -o 1234 -g 1234 /opt/qbop/data /opt/qbop/log

# set build identity environment variables after cacheable build layers
ARG VERSION=development
ARG COMMIT_SHA=unknown
ARG BUILD_DATE=unknown
ENV VERSION=${VERSION} \
    COMMIT_SHA=${COMMIT_SHA} \
    BUILD_DATE=${BUILD_DATE}

USER 1234:1234

VOLUME ["/opt/qbop/data/", "/opt/qbop/log/"]

EXPOSE 4567

HEALTHCHECK --interval=30s --timeout=3s --start-period=20s --retries=3 \
    CMD ["ruby", "-rnet/http", "-e", "http = Net::HTTP.new('127.0.0.1', 4567, nil); http.open_timeout = http.read_timeout = 1; exit(http.get('/healthz').code == '204') rescue exit(1)"]

ENTRYPOINT ["/opt/qbop/config/container-entrypoint.sh"]
