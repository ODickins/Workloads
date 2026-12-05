# SFTPGo (AGPL-3.0, unmodified) + ftp-user helper. Runs as uid 1000.
FROM drakkan/sftpgo:v2.7.6-alpine@sha256:484f430b2115ec8e015644b1a5e54a5f5b8568f883cb5146e9043885f691d8f7

USER root
RUN apk add --no-cache curl
COPY --chmod=0755 ftp-user ftp-server-start /usr/local/bin/
USER 1000:1000

# Container ports (non-root, so all >1023). The Service maps e.g. 990 -> 2990 and 22 -> 2022.
#   2990        FTPS (implicit TLS)
#   2022        SFTP
#   1024-1034   FTP passive data
EXPOSE 2990 2022 1024-1034

# Needs SFTPGO_DEFAULT_ADMIN_USERNAME / SFTPGO_DEFAULT_ADMIN_PASSWORD.
CMD ["ftp-server-start"]
