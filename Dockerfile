# The deployer image of the Google Cloud Marketplace listing (decision 0190). Build it from this directory:
#   docker build --platform linux/amd64 --build-arg REGISTRY=... --build-arg VERSION=... \
#     --build-arg PARTNER_ID=... --build-arg PRODUCT_ID=... .
ARG DEPLOYER_BASE=gcr.io/cloud-marketplace-tools/k8s/deployer_helm:latest
FROM ${DEPLOYER_BASE}

# REGISTRY is the listing's staging repository, VERSION the release (for example 2.0.0): the tag of every image.
ARG REGISTRY
ARG VERSION
ARG PARTNER_ID
ARG PRODUCT_ID

COPY chart /build/data/chart
COPY data-test/chart /build/data-test/chart
COPY schema.yaml /build/schema.yaml
COPY data-test/schema.yaml /build/data-test-schema.yaml

RUN set -eu; \
    : "${REGISTRY:?}" "${VERSION:?}" "${PARTNER_ID:?}" "${PRODUCT_ID:?}"; \
    export REGISTRY VERSION PARTNER_ID PRODUCT_ID; \
    vars='$REGISTRY $VERSION $PARTNER_ID $PRODUCT_ID'; \
    mkdir -p /data/chart /data-test/chart; \
    envsubst "$vars" < /build/data/chart/values.yaml > /build/values.yaml; \
    mv /build/values.yaml /build/data/chart/values.yaml; \
    tar -czf /data/chart/chart.tar.gz -C /build/data chart; \
    tar -czf /data-test/chart/chart.tar.gz -C /build/data-test chart; \
    envsubst "$vars" < /build/schema.yaml > /data/schema.yaml; \
    envsubst "$vars" < /build/data-test-schema.yaml > /data-test/schema.yaml; \
    rm -rf /build

# Verification waits for the database migration and for every service.
ENV WAIT_FOR_READY_TIMEOUT=1200
ENV TESTER_TIMEOUT=300
