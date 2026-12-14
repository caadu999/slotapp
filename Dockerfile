# syntax=docker/dockerfile:1


ARG PYTHON_VERSION=3.13

FROM python:${PYTHON_VERSION}-slim AS builder

ARG POETRY_VERSION=2.4.1

ENV PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    POETRY_NO_INTERACTION=1 \
    POETRY_VIRTUALENVS_CREATE=false \
    VIRTUAL_ENV=/opt/venv \
    PATH="/opt/venv/bin:/opt/poetry/bin:$PATH"

RUN python -m venv /opt/poetry \
    && /opt/poetry/bin/pip install "poetry==${POETRY_VERSION}"

RUN python -m venv /opt/venv

WORKDIR /app

COPY pyproject.toml poetry.lock ./


FROM builder AS deps-main

RUN --mount=type=cache,target=/root/.cache/pypoetry \
    poetry install --only main --no-root --no-ansi

FROM builder AS deps-dev

RUN --mount=type=cache,target=/root/.cache/pypoetry \
    poetry install --with dev --no-root --no-ansi

FROM python:${PYTHON_VERSION}-slim AS runtime-base

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    VIRTUAL_ENV=/opt/venv \
    PATH="/opt/venv/bin:$PATH" \
    PYTHONPATH=/app/src
WORKDIR /app

FROM runtime-base AS dev
COPY --from=deps-dev /opt/venv /opt/venv

COPY src ./src
COPY tests ./tests

EXPOSE 8000
CMD ["uvicorn", "slotapp.app:app", "--host", "0.0.0.0", "--port", "8000", "--reload", "--reload-dir", "/app/src"]


FROM runtime-base AS prod
RUN groupadd --system --gid 1000 app \
    && useradd --system --uid 1000 --gid app --no-create-home app
COPY --from=deps-main /opt/venv /opt/venv

COPY src ./src
USER app
EXPOSE 8000
CMD ["uvicorn", "slotapp.app:app", "--host", "0.0.0.0", "--port", "8000"]