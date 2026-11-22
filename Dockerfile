# syntax=docker/dockerfile:1.7

# -- build: the virtual environment, from uv.lock -------------------------------------------------------------------
FROM python:3.12-slim AS build

COPY --from=ghcr.io/astral-sh/uv:0.13.7 /uv /bin/uv

# evilflowers-worker is a git dependency (pinned commit in uv.lock); uv clones it with the git CLI.
RUN apt-get update && \
    apt-get install -y --no-install-recommends git && \
    rm -rf /var/lib/apt/lists/*

ENV UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy \
    UV_PYTHON_DOWNLOADS=never \
    UV_PROJECT_ENVIRONMENT=/app/.venv

WORKDIR /app

# Dependencies first (cached while only the code changes).
RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=type=bind,source=uv.lock,target=uv.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    uv sync --frozen --no-dev --all-extras --no-install-project

COPY pyproject.toml uv.lock README.md ./
COPY src ./src
RUN --mount=type=cache,target=/root/.cache/uv \
    uv sync --frozen --no-dev --all-extras --no-editable

# -- runtime -----------------------------------------------------------------------------------------------------------
FROM python:3.12-slim

WORKDIR /app
COPY --from=build /app/.venv /app/.venv

# Transitional: the dev manifest (knowledge `evilflowers.yaml.j2`) still starts the old layout with
# `celery --workdir src -A worker worker …`. Drop this once it runs `-A evilflowers_image.worker`.
RUN mkdir /app/src && echo "from evilflowers_image.worker import app  # noqa: F401" > /app/src/worker.py

ARG IMAGE_TAG=dev
# The evilflowers-worker commit CI locked and built with (also the image label
# sk.stuba.elvira.evilflowers-worker.revision): which kit a running pod has, without reading its venv.
ARG EVILFLOWERS_WORKER_REVISION=unknown
# No REMAP_SIGTERM: SIGTERM (scale-in, rollout) is evilflowers-worker's shutdown. The job runs on for
# WORKER_SOFT_SHUTDOWN_TIMEOUT, then it is cancelled and requeued at once (WORKER_CANCEL_TIMEOUT at most).
ENV PATH=/app/.venv/bin:$PATH \
    PYTHONUNBUFFERED=1 \
    IMAGE_TAG=${IMAGE_TAG} \
    EVILFLOWERS_WORKER_REVISION=${EVILFLOWERS_WORKER_REVISION}

# Prefork with one child: Flower can inspect the worker while a book is being cropped (with --pool=solo it
# cannot), and telemetry starts in the child (worker_process_init).
# No --queues: the settings choose them: IMAGE_QUEUE (evilflowers.image) and, during the rename (#8, knowledge#14),
# IMAGE_LEGACY_QUEUE (evilflowers_image); or with IMAGE_STANDALONE=1 both standalone queues. A `--queues` here would
# make the digitalizer's Deployment of this image consume the catalog's queues. A Deployment that wants a subset
# passes `-Q`, e.g. the interactive-only replica: `-Q evilflowers_image.standalone.interactive`.
CMD ["celery", "-A", "evilflowers_image.worker", "worker", "--loglevel=INFO", "-E", "--concurrency=1"]
