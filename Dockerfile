FROM ghcr.io/astral-sh/uv:0.12.19 AS uv

# Pinned by digest: a floating tag would silently change the base OS and
# reintroduce vulnerabilities that the CI image scan catches.
FROM python:3.12-slim@sha256:37fc60d303cb9294d3718b5b48998a0210bb1c73611c1399ef5eb7964c0536e5

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    UV_COMPILE_BYTECODE=1 \
    UV_LINK_MODE=copy

COPY --from=uv /uv /uvx /bin/
WORKDIR /app

# Apply Debian security updates (for example libzstd1 CVE-2026-124851) that
# may not yet be in the pinned base digest.
RUN apt-get update \
    && apt-get upgrade -y \
    && rm -rf /var/lib/apt/lists/*

COPY pyproject.toml uv.lock ./
RUN uv sync --frozen --no-dev --no-install-project

COPY README.md ./
COPY src ./src
COPY experiments ./experiments
COPY data ./data
RUN uv sync --frozen --no-dev

RUN useradd --create-home --uid 10001 appuser \
    && mkdir -p /models/huggingface /app/results /app/traces \
    && chown -R appuser:appuser /models /app/results /app/traces
USER appuser

EXPOSE 8000
CMD ["uv", "run", "--no-sync", "uvicorn", "llm_app.main:app", "--app-dir", "src", "--host", "0.0.0.0", "--port", "8000", "--proxy-headers", "--forwarded-allow-ips=*"]
