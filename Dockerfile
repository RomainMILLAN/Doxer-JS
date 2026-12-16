# Compilation : TypeScript (binaire Go natif) ne sort jamais de cette étape.
FROM node:26-slim AS build

WORKDIR /build
COPY ./app/package.json ./app/package-lock.json ./
RUN npm ci --ignore-scripts --no-audit --no-fund
COPY ./app ./
RUN npx tsc

# Image de prod : dépendances d'exécution et code compilé seulement.
# Nommée « base » : le compose de prod la cible (target: base).
FROM node:26-slim AS base

ENV TZ=Europe/Paris
ENV NODE_ENV=production

# Correctifs Debian publiés depuis la construction de l'image de base.
RUN apt-get update \
    && apt-get upgrade -y --no-install-recommends \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /home/node/app
COPY ./app/package.json ./app/package-lock.json ./
# npm (et le tar qu'il embarque) n'est plus utile une fois les dépendances installées.
RUN npm ci --omit=dev --ignore-scripts --no-audit --no-fund \
    && npm cache clean --force \
    && rm -rf /usr/local/lib/node_modules/npm /usr/local/bin/npm /usr/local/bin/npx
COPY --from=build /build/dist ./dist

CMD ["node", "dist/index.js"]
