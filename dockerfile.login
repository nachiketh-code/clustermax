# Dockerfile.login
FROM ghcr.io/slinkyproject/login-pyxis:26.05.6-ubuntu26.04
USER root
RUN apt-get update && apt-get install -y --no-install-recommends \
      sudo lmod python3 python3-venv python3-pip git vim curl && \
    rm -rf /var/lib/apt/lists/*
