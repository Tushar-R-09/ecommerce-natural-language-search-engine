FROM python:3.12-slim

# Python, Hugging Face model cache, and uv settings
# UV_NO_CACHE: don't keep a copy of every downloaded wheel inside the image
ENV PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    HF_HOME=/app/.cache/huggingface \
    UV_NO_CACHE=1

# Application directory
WORKDIR /app

# Create non-root application user (chown here is cheap: directories are still empty)
RUN useradd -m -u 1000 -s /bin/bash appuser && \
    mkdir -p /app/.cache/huggingface /app/data && \
    chown -R appuser:appuser /app

# Install uv
RUN pip install --no-cache-dir uv

# Everything below runs as appuser, so files are created with the right owner.
# This avoids a final `chown -R` layer, which would duplicate the venv and models.
USER appuser

# Copy dependency files first (optimizes Docker layer caching)
COPY --chown=appuser:appuser pyproject.toml uv.lock README.md ./

# Install project dependencies (CPU-only PyTorch on Linux, see pyproject.toml)
RUN uv sync --frozen --no-dev

# Pre-download and cache ML models for offline resilience and fast cold-starts
COPY --chown=appuser:appuser scripts/download_models.py ./scripts/download_models.py
RUN uv run python scripts/download_models.py

# Copy application code
COPY --chown=appuser:appuser app ./app
COPY --chown=appuser:appuser src ./src
COPY --chown=appuser:appuser scripts ./scripts
COPY --chown=appuser:appuser brand_vocab ./brand_vocab

# Streamlit port
EXPOSE 8501

# Start Streamlit
CMD ["uv", "run", "streamlit", "run", "app/streamlit_app.py", \
    "--server.address=0.0.0.0", \
    "--server.port=8501"]
