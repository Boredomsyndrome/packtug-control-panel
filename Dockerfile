# syntax=docker/dockerfile:1

# ---------------------------------------------------------------------------
# Stage 1 — build the React/Vite panel. dist/ is gitignored, so the image
# cannot rely on a host-built copy; this stage makes `docker compose up
# --build` the only command needed on a Docker host.
# ---------------------------------------------------------------------------
FROM node:22-slim AS web

WORKDIR /web

# deps first for layer caching
COPY package.json package-lock.json ./
RUN npm ci

COPY index.html vite.config.ts tsconfig.json tsconfig.app.json tsconfig.node.json ./
COPY src ./src
RUN npm run build

# ---------------------------------------------------------------------------
# Stage 2 — the fused FastAPI hub (robot plane + arm/vision bridge + SPA).
# robot/ is NOT copied: the robot is never containerized.
# ---------------------------------------------------------------------------
FROM python:3.14-slim

LABEL org.opencontainers.image.title="packtug webctl hub" \
      org.opencontainers.image.description="Fused FastAPI hub: robot plane + arm/vision bridge + combined SPA (v4.1.0)"

ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1 PIP_NO_CACHE_DIR=1

WORKDIR /app

# opencv-headless runtime libs (no libGL needed for headless wheels)
RUN apt-get update \
 && apt-get install -y --no-install-recommends libglib2.0-0 \
 && rm -rf /var/lib/apt/lists/*

# deps first for layer caching
COPY backend/requirements.txt /app/backend/requirements.txt
RUN pip install -r /app/backend/requirements.txt

# the app: ONE FastAPI backend (robot plane + arm/vision bridge) + the
# frontend built in stage 1.
COPY VERSION /app/VERSION
COPY backend/ /app/backend/
COPY --from=web /web/dist /app/dist

# waypoints + lock live outside the image
ENV WEBCTL_DATA_DIR=/data
RUN mkdir -p /data
VOLUME /data

EXPOSE 8090

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s \
    CMD python3 -c "import urllib.request as u; u.urlopen('http://127.0.0.1:8090/api/health', timeout=3).read()"

# same flags the live tmux hub runs with (ws keepalive tuned for robot VPNs)
CMD ["python3", "-m", "uvicorn", "webctl.asgi:application", \
     "--app-dir", "/app/backend", "--host", "0.0.0.0", "--port", "8090", \
     "--ws-ping-interval", "30", "--ws-ping-timeout", "120"]
