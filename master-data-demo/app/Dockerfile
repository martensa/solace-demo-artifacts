# check=skip=InvalidDefaultArgInFrom
# (the line above is a BuildKit directive: PYTHON_BASE_IMAGE has no
# default on purpose, defaults.env is the one place for its digest)
# mdd-app: the backend and UI of the master data distribution demo, the
# history seed (python -m mdd.seed) and the checks (python -m mdd.probe).
#
# Built and pushed by install.sh, roughly:
#   docker build --build-arg PYTHON_BASE_IMAGE="$PYTHON_BASE_IMAGE" \
#     --build-arg MDD_VERSION="$MDD_VERSION" \
#     -f app/Dockerfile -t registry.solace.lab/mdd/app:<version>-<srchash> .
# The build context is master-data-demo/ (the schemas are shared with
# the ConfigMap keys); .dockerignore lets only app/ and schemas/ in.
# PYTHON_BASE_IMAGE comes from defaults.env (python:3.13-slim referenced
# by digest, the same base as ssk-deployment). Target: linux/arm64.
ARG PYTHON_BASE_IMAGE
FROM ${PYTHON_BASE_IMAGE}

ARG MDD_VERSION=0.0.0
LABEL org.opencontainers.image.title="master-data-demo app" \
      org.opencontainers.image.source="https://github.com/martensa/solace-demo-artifacts/tree/master/master-data-demo/app" \
      org.opencontainers.image.version="${MDD_VERSION}"

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    HOME=/tmp \
    MDD_SCHEMA_DIR=/app/schemas \
    MDD_STATIC_DIR=/app/static

COPY app/requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir --require-hashes --only-binary=:all: \
      -r /app/requirements.txt

COPY schemas /app/schemas
COPY app/mdd /app/mdd
COPY app/static /app/static
RUN python3 -m compileall -q /app/mdd && echo "${MDD_VERSION}" > /app/VERSION

WORKDIR /app
USER 10001:10001
EXPOSE 8080
CMD ["python3", "-m", "uvicorn", "mdd.server:app", "--host", "0.0.0.0", \
     "--port", "8080", "--no-access-log", "--timeout-graceful-shutdown", "5"]
