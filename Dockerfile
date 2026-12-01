FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PORT=5000 \
    HF_HOME=/home/docsensei/.cache/huggingface

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        libgomp1 \
        poppler-utils \
        tesseract-ocr \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --create-home --uid 10001 docsensei

WORKDIR /app

# Install the CPU-only PyTorch wheel. This avoids bundling CUDA libraries in
# an image that will run on CPU-only Elastic Beanstalk instances.
RUN pip install --index-url https://download.pytorch.org/whl/cpu torch

COPY requirements.txt ./requirements.txt
RUN pip install -r requirements.txt \
    && pip install pytesseract pdf2image

COPY app.py ./app.py
COPY templates ./templates

RUN mkdir -p /app/uploads /app/tmp /home/docsensei/.cache/huggingface \
    && chown -R docsensei:docsensei /app /home/docsensei

USER docsensei

EXPOSE 5000

CMD ["gunicorn", "--bind", "0.0.0.0:5000", "--workers", "1", "--threads", "2", "--timeout", "300", "app:app"]
