FROM node:24-bookworm-slim@sha256:39a4259b6f744868a8228742ad45aa3026f97302e5eec2fa4a38b30ca0a66e12 AS build

WORKDIR /asset
COPY package.json package-lock.json ./
RUN npm ci
COPY tsconfig.json ./
COPY src ./src
RUN npx esbuild src/validator.ts \
  --bundle \
  --platform=node \
  --target=node24 \
  --format=cjs \
  --outfile=dist/validator.cjs

FROM node:24-bookworm-slim@sha256:39a4259b6f744868a8228742ad45aa3026f97302e5eec2fa4a38b30ca0a66e12 AS ric-build

RUN apt-get update \
  && apt-get install -y --no-install-recommends \
    cmake \
    g++ \
    libcurl4-openssl-dev \
    make \
    pkg-config \
    python3 \
    xz-utils \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /var/runtime
COPY validator-image/package.json validator-image/package-lock.json ./
RUN npm ci --omit=dev \
  && npm cache clean --force

FROM node:24-bookworm-slim@sha256:39a4259b6f744868a8228742ad45aa3026f97302e5eec2fa4a38b30ca0a66e12 AS runtime

ARG FFMPEG_VERSION=7:5.1.9-0+deb12u1

RUN apt-get update \
  && apt-get install -y --no-install-recommends ca-certificates "ffmpeg=${FFMPEG_VERSION}" \
  && ffprobe -version \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /var/runtime
COPY --from=ric-build /var/runtime/node_modules ./node_modules

WORKDIR /var/task
COPY --from=build /asset/dist/validator.cjs ./dist/validator.cjs

ENTRYPOINT ["/var/runtime/node_modules/.bin/aws-lambda-ric"]
CMD ["dist/validator.handler"]
