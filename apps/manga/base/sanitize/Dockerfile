FROM alpine:3.22

RUN apk add --no-cache \
        clamav \
        ghostscript \
        libarchive-tools \
        p7zip \
        unzip \
        zip

COPY sanitize.sh /usr/local/bin/sanitize

ENTRYPOINT ["/usr/local/bin/sanitize"]