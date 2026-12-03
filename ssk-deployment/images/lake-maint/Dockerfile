# lake-maint: Delta table maintenance for s3://lake (OPTIMIZE, VACUUM,
# checkpoint, log cleanup) and the smoke-test commit watcher.
#
# Built and pushed by scripts/build-images.sh, roughly:
#   docker build \
#     --build-arg PYTHON_BASE_IMAGE="$PYTHON_BASE_IMAGE" \
#     --build-arg LAKE_MAINT_VERSION="$LAKE_MAINT_VERSION" \
#     -t registry.solace.lab/ssk/lake-maint:<version>-<srchash> \
#     images/lake-maint
# PYTHON_BASE_IMAGE comes from defaults.env (python:3.13-slim pinned by
# digest, already in the local image cache). Target: linux/arm64.
ARG PYTHON_BASE_IMAGE
FROM ${PYTHON_BASE_IMAGE}

ARG LAKE_MAINT_VERSION=0.0.0
LABEL org.opencontainers.image.title="ssk lake-maint" \
      org.opencontainers.image.source="https://github.com/martensa/solace-demo-artifacts/tree/master/ssk-deployment/images/lake-maint" \
      org.opencontainers.image.version="${LAKE_MAINT_VERSION}"

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    HOME=/tmp

COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir --require-hashes --only-binary=:all: \
      -r /app/requirements.txt

COPY lake_maint.py /app/lake_maint.py
RUN printf '#!/bin/sh\nexec python3 /app/lake_maint.py "$@"\n' \
      > /usr/local/bin/lake-maint \
    && chmod 0755 /usr/local/bin/lake-maint \
    && python3 -m py_compile /app/lake_maint.py \
    && rm -rf /app/__pycache__

USER 10001:10001
ENTRYPOINT ["lake-maint"]
CMD ["run"]
