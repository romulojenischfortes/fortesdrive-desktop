FROM node:20-alpine

# rsync faz a cópia de segurança incremental por hardlink: cada nova cópia só
# ocupa espaço do que mudou desde a anterior.
RUN apk add --no-cache rsync

WORKDIR /app
COPY server.js ./
COPY nextcloud.js ./
COPY backup.js ./

ENV NODE_ENV=production \
    PORT=8790 \
    DATA_DIR=/data \
    BACKUP_SOURCE=/data \
    BACKUP_DIR=/var/lib/fd-gateway/backup \
    BACKUP_STATUS_FILE=/var/lib/fd-gateway/status/backup.json

# A pasta de dados é o volume montado pelo docker-compose; a área de preparo
# (.tmp) é criada pelo próprio gateway, dentro dela.
RUN mkdir -p /data/.tmp /var/lib/fd-gateway/backup /var/lib/fd-gateway/status

EXPOSE 8790

# O teste de saúde é do gateway (o Nextcloud pode estar subindo ainda; o estado
# dele aparece em /v1/status como "armazenamento fora do ar" até ficar pronto).
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.PORT||8790)+'/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

CMD ["node", "server.js"]