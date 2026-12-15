# Build upstream Paperclip from a pinned ref.
# PAPERCLIP_REF and PAPERCLIP_RUNNER_TAG move together: the tag is the
# published Runner image built from that ref's Runner inputs (upstream's
# `docker build --target runner-artifacts-identity` prints it). Using the
# published image means this build needs no Rust toolchain.
ARG PAPERCLIP_RUNNER_TAG=inputs-f2ff4439c70c641a72aec7898a91a44a82a63115d302c72ae6473fdba0bb089c
FROM ghcr.io/paperclipai/paperclip-runner:${PAPERCLIP_RUNNER_TAG} AS runner-artifacts

FROM node:24-bookworm AS paperclip-build
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    git \
    && rm -rf /var/lib/apt/lists/*
RUN corepack enable

ARG PAPERCLIP_REPO=https://github.com/paperclipai/paperclip.git
ARG PAPERCLIP_REF=v2026.1207.0

WORKDIR /paperclip
RUN git clone --depth 1 --branch "${PAPERCLIP_REF}" "${PAPERCLIP_REPO}" .
RUN pnpm install --frozen-lockfile
# The server vendors the prebuilt Runner (upstream Dockerfile `build` stage).
COPY --from=runner-artifacts /runner-package/dist /paperclip/packages/paperclip-runner/dist
COPY --from=runner-artifacts /runner-package/node_modules/.cache/paperclip-runner-build-inputs.json /paperclip/packages/paperclip-runner/node_modules/.cache/paperclip-runner-build-inputs.json
# The published Runner was stamped against upstream's Docker context, which
# .dockerignore trims (tests, docs, ...). This git checkout is untrimmed, so
# the stamp's input digest cannot match and the vendor step would try to
# rebuild the Runner with Rust. Re-stamp the prebuilt dist against this tree
# (begin and finish must share one shell), then require it to be current.
RUN cd packages/paperclip-runner \
    && node scripts/record-build-inputs.mjs --begin \
    && node scripts/record-build-inputs.mjs --finish
ENV PAPERCLIP_RUNNER_VENDOR_REQUIRE_CURRENT=1
RUN node server/scripts/prepare-runner-vendor.mjs
ENV NODE_OPTIONS=--max-old-space-size=4096
RUN pnpm --filter @paperclipai/ui build
RUN pnpm --filter @paperclipai/plugin-sdk build
RUN PAPERCLIP_TSC_EMIT_ONLY=1 pnpm --filter @paperclipai/server build
RUN test -f server/dist/index.js

# Runtime image (direct Paperclip server, no wrapper).
FROM node:24-bookworm
ENV NODE_ENV=production
ENV CLAUDE_CODE_BUBBLEWRAP=1
# Match upstream production image defaults (paperclipai/paperclip Dockerfile) so
# agent tooling, OpenCode, and config paths behave the same in containers.
ENV HOME=/paperclip \
    PAPERCLIP_INSTANCE_ID=default \
    PAPERCLIP_CONFIG=/paperclip/instances/default/config.json \
    OPENCODE_ALLOW_ALL_MODELS=true \
    GEMINI_SANDBOX=false

RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    git \
    jq \
    openssh-client \
    ripgrep \
    tini \
    && rm -rf /var/lib/apt/lists/*
RUN corepack enable

WORKDIR /app
COPY --from=paperclip-build /paperclip /app

WORKDIR /wrapper
COPY package.json /wrapper/package.json
RUN npm install --omit=dev && npm cache clean --force
COPY src /wrapper/src
COPY scripts/entrypoint.sh /wrapper/entrypoint.sh
COPY scripts/bootstrap-ceo.mjs /wrapper/template/bootstrap-ceo.mjs
RUN chmod +x /wrapper/entrypoint.sh

# Optional local adapters/tools parity with upstream Dockerfile.
# Pinned (not @latest): an unpinned upstream release could break builds for
# every new deploy of this template with no warning. Bump deliberately.
RUN npm install --global --omit=dev \
    @anthropic-ai/claude-code@2.1.280 \
    @openai/codex@0.156.1 \
    opencode-ai@1.18.32 \
    @google/gemini-cli@0.60.0
RUN npm install --global --omit=dev tsx@4.23.15
RUN mkdir -p /paperclip \
    && chown -R node:node /app /paperclip /wrapper

# Railway sets PORT at runtime and this process binds to it.
# Entrypoint runs as root, fixes /paperclip volume permissions, then execs as node.
EXPOSE 3100
# tini, not node, is PID 1. The entrypoint ends in `exec`, so without an init
# node inherits PID 1 and never wait()s the orphans the kernel re-parents onto
# it — agent runs spawn git/claude/esbuild/sh descendants that outlive their
# leader, so they pile up as permanent zombies until the cgroup pid limit is
# exhausted and every fork() in the container fails.
ENTRYPOINT ["/usr/bin/tini", "--", "/wrapper/entrypoint.sh"]
CMD ["node", "/wrapper/src/server.js"]
