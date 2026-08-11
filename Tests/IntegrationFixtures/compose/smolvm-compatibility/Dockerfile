FROM alpine:latest

RUN apk add --no-cache busybox-extras \
    && mkdir -p /mnt/bind /var/lib/strudel /srv
COPY index.html /srv/index.html

CMD ["httpd", "-f", "-p", "8080", "-h", "/srv"]
