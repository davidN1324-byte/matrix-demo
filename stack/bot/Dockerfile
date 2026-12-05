# Matrix admin bot (docs/stack/admin-bot.md). Python + mautrix with encryption (python-olm: prebuilt wheels for 3.12).
# Runs in the backend network without internet access; packages are installed only at build time.
FROM python:3.12.16-slim-bookworm
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir --only-binary=:all: -r /app/requirements.txt \
 && useradd -u 10001 -M -d /data -s /usr/sbin/nologin adminbot
COPY adminbot /app/adminbot
WORKDIR /app
USER 10001:10001
ENTRYPOINT ["python", "-m", "adminbot"]
CMD ["run"]
