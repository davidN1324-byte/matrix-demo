# One-shot render container: builds synapse, mas, element configs from stack/templates and .env
# on every stack start (same on Linux and Windows). The other services wait for it to finish.
FROM alpine:3.22
RUN apk add --no-cache gettext-envsubst
COPY render.sh /render.sh
ENTRYPOINT ["sh", "/render.sh"]
