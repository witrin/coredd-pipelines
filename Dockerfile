FROM python:3.13-slim AS pipelines

RUN adduser --disabled-password --gecos "" dagster \
    && mkdir -p /srv/bug-request/src /etc/dagster /var/lib/dagster /var/log/dagster \
    && chown -R dagster:dagster /srv/bug-request /etc/dagster /var/lib/dagster /var/log/dagster

WORKDIR /usr/local/src/

RUN apt update \
    && apt install -y openjdk-25-jre-headless \
    && mkdir -p /usr/local/share/java \
    && apt clean && rm -rf /var/lib/apt/lists/*

COPY --from=gumtreediff/gumtree@sha256:537e629db5fce56ea59d56b9ca6ea20c1775dda08b89a6b6b44ff235cb2d779d \
    /opt/gumtree/lib/gumtree.jar /usr/local/share/java/gumtree.jar

COPY pyproject.toml requirements.lock ./

RUN pip install uv \
    && uv pip sync --system requirements.lock \
    && pip install debugpy

ENV DAGSTER_HOME=/etc/dagster \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONPATH=/usr/local/lib/python3.13/site-packages:/usr/local/src \
    LOG_FORMAT=json \
    LOG_LEVEL=INFO

RUN printf "/usr/local/src/components\nimport logs\n" > \
    /usr/local/lib/python3.13/site-packages/99-logging.pth \
    && printf "/usr/local/src/components\nimport exceptions\n" > \
    /usr/local/lib/python3.13/site-packages/99-exceptions.pth

COPY .dagster/cloud/dagster.yaml .dagster/cloud/workspace.yaml /etc/dagster/

COPY .dagster/components/ ./components/
COPY src/ ./benchmark/

USER dagster

EXPOSE 8080

ENTRYPOINT []

FROM pipelines AS job

COPY .dagster/cloud/job/dagster.yaml /etc/dagster/

ENTRYPOINT ["/usr/local/bin/python", "/usr/local/src/components/entrypoint.py"]

FROM google/cloud-sdk:slim AS console

RUN apt update -y && \
    apt install -y wget gpg lsb-release && \
    wget -O- https://apt.releases.hashicorp.com/gpg | gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] \
    https://apt.releases.hashicorp.com $(lsb_release -cs) main" > /etc/apt/sources.list.d/hashicorp.list && \
    apt update -y && \
    apt install -y terraform && \
    terraform -version && \
    apt clean && rm -rf /var/lib/apt/lists/*

WORKDIR /workspace

COPY .cloud/ /workspace/

ENTRYPOINT ["/bin/bash"]

FROM node:22-slim AS annotation

WORKDIR /usr/local/annotation/

COPY .argilla/annotation/package.json .argilla/annotation/package-lock.json* ./

RUN npm install && npx playwright install --with-deps chromium

COPY .argilla/annotation/ .

RUN npx vite build

EXPOSE 5173

CMD ["npx", "vite", "--host", "0.0.0.0"]

FROM argilla/argilla-server:v2.8.0 AS evaluation

COPY .argilla/oauth.yml /etc/argilla/oauth.yml
COPY --from=annotation /usr/local/annotation/dist/ \
     /opt/venv/lib/python3.13/site-packages/argilla_server/static/annotation/
COPY .argilla/annotation.js \
     /opt/venv/lib/python3.13/site-packages/argilla_server/static/annotation/adapter.js
COPY .argilla/permissions.py \
     /opt/venv/lib/python3.13/site-packages/argilla_overrides.py
COPY .argilla/annotators.py \
     /opt/venv/lib/python3.13/site-packages/argilla_annotators.py
COPY .argilla/permissions.pth \
     /opt/venv/lib/python3.13/site-packages/permissions.pth

FROM pipelines AS notebooks

USER root

RUN rm /usr/local/lib/python3.13/site-packages/99-logging.pth \
    && rm /usr/local/lib/python3.13/site-packages/99-exceptions.pth \
    && uv pip install --system ".[notebooks]"

ENTRYPOINT ["/bin/bash"]

FROM python:3.13-slim AS mirror

# Build with the mirror root as a named context:
#   docker buildx build --target mirror --build-context archive=<mirror root> .
WORKDIR /usr/local/src/

COPY requirements.lock ./

RUN pip install uv \
    && grep -E '^(anyio|click|h11|idna|jinja2|markdown-it-py|markupsafe|mdurl|pygit2|pygments|sniffio|starlette|typing-extensions|uvicorn\[standard\]|cffi|pycparser)==' requirements.lock > mirror.txt \
    && uv pip install --system -r mirror.txt \
    && pip uninstall -y uv \
    && adduser --disabled-password --gecos "" mirror

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONPATH=/usr/local/src

COPY src/mirror/ ./benchmark/mirror/
COPY --from=archive --chown=mirror:mirror . /srv/mirror/

USER mirror

EXPOSE 8080

CMD ["python", "-m", "benchmark.mirror.server", "/srv/mirror", "--host", "0.0.0.0"]
