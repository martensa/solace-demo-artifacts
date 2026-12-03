# kcat toolbox for ssk-deployment (deploy/kcat in ssk-solace-lab).
# edenhill/kcat is not multi-arch, so kcat comes from the Alpine package.
#
# Build: scripts/build-images.sh, roughly
#   docker build \
#     --build-arg ALPINE_BASE_IMAGE="$ALPINE_BASE_IMAGE" \
#     --build-arg KCAT_VERSION="$KCAT_VERSION" \
#     -t registry.solace.lab/ssk/kcat:<version>-<srchash> images/kcat
# ALPINE_BASE_IMAGE and KCAT_VERSION come from defaults.env. The build
# needs access to the Alpine package mirror.
ARG ALPINE_BASE_IMAGE
FROM ${ALPINE_BASE_IMAGE}
ARG KCAT_VERSION
RUN apk add --no-cache "kcat=${KCAT_VERSION}"
USER 65532:65532
ENTRYPOINT []
CMD ["kcat", "-V"]
