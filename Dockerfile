ARG PROJECT_NAME=ml-deployment
ARG PY_VER_FULL=3.13.15

FROM python:${PY_VER_FULL} AS builder
ARG SYS_PACKAGES
ARG PROJECT_NAME

COPY --from=ghcr.io/astral-sh/uv:latest /uv /uvx /bin/

ENV PROJECT_HOME=/opt/${PROJECT_NAME}
ENV UV_COMPILE_BYTECODE=1
ENV UV_LINK_MODE=copy
ENV UV_PROJECT_ENVIRONMENT=${PROJECT_HOME}/.venv

RUN apt-get update --no-install-recommends \
  && apt-get install --no-install-recommends --yes \
  && apt-get autoremove \
  && apt-get clean

WORKDIR ${PROJECT_HOME}

# Dependencies first, in their own cached layer -- they change far less often than app/.
RUN --mount=type=cache,target=/root/.cache/uv \
    --mount=type=bind,source=uv.lock,target=uv.lock \
    --mount=type=bind,source=pyproject.toml,target=pyproject.toml \
    uv sync --locked --no-dev

COPY app app/

FROM python:${PY_VER_FULL}-slim AS prod
ARG SYS_PACKAGES
ARG PROJECT_NAME

ENV PROJECT_HOME=/opt/${PROJECT_NAME}
ENV PATH=${PROJECT_HOME}/.venv/bin${PATH:+":$PATH"}

RUN apt-get update --no-install-recommends \
  && apt-get install --no-install-recommends --yes \
  ${SYS_PACKAGES} \
  && apt-get autoremove \
  && apt-get clean

WORKDIR ${PROJECT_HOME}

COPY --from=builder ${PROJECT_HOME}/.venv ${PROJECT_HOME}/.venv
COPY --from=builder ${PROJECT_HOME}/app app/

ENV USERNAME=metaflow_user
