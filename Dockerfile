FROM node:26-slim AS base

ENV TZ=Europe/Paris

RUN mkdir -p /home/node/app/logs
WORKDIR /home/node/app
COPY ./app /home/node/app

RUN npm ci
RUN npx tsc
CMD ["npm", "run", "start"]
