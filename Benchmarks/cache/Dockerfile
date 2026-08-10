# syntax=docker/dockerfile:1

FROM alpine:3.20

ARG CACHE_ROUND=default

RUN --mount=type=cache,target=/var/cache/strudel \
    sh -c 'printf "%s\n" "$CACHE_ROUND" >> /var/cache/strudel/trace && test -s /var/cache/strudel/trace'

RUN printf 'benchmark-cache-image\n' > /cache-marker
