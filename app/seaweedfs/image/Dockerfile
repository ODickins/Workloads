# SeaweedFS (Apache-2.0, unmodified) + s3-user helper. Runs as uid 1000 (the image's "seaweed" user).
FROM chrislusf/seaweedfs:4.56@sha256:01e431db4f26c46be5c9a038e52931e7a067066b4d1fa3cbf08f720481f8466d

USER root
RUN apk add --no-cache jq
COPY --chmod=0755 s3-user seaweedfs-start /usr/local/bin/
USER 1000:1000

# Upstream's entrypoint sets this, then drops root with su-exec. This image starts as uid 1000
# and skips that entrypoint, so the FIPS default is set here instead.
ENV GODEBUG=fips140=on

# Container ports (non-root, so all >1023):
#   8333    S3 API (HTTP, or HTTPS when SEAWEEDFS_S3_TLS=true)
#   12535   Admin web UI (login required)
# Master, volume and filer listen on 127.0.0.1 only.
EXPOSE 8333 12535

# One pod runs three containers from this image: seaweedfs-start server | s3 | admin
ENTRYPOINT []
CMD ["seaweedfs-start", "server"]
