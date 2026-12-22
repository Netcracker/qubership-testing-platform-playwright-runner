# Rebuild s5cmd with patched Go (Xray: github.com/golang/go -> 1.26.11).
FROM golang:1.26.11-bookworm AS s5cmd
RUN git clone --depth 1 --branch v2.3.0 https://github.com/peak/s5cmd.git /src
WORKDIR /src
RUN CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags="-s -w" -o /s5cmd .

FROM mcr.microsoft.com/playwright:v1.62.1-noble AS base
RUN npm install -g npm@11.21.3 --no-fund --no-audit

# Dependencies are installed in a separate stage, so the token never reaches the final image.
FROM base AS deps
WORKDIR /app
COPY package.json package-lock.json .npmrc ./
COPY packages/ ./packages/
# NODE_AUTH_TOKEN (GITHUB_TOKEN in CI) reads @netcracker/* from GitHub Packages during npm ci.
ARG NODE_AUTH_TOKEN
RUN if [ -n "${NODE_AUTH_TOKEN}" ]; then \
      printf '\n//npm.pkg.github.com/:_authToken=%s\n' "${NODE_AUTH_TOKEN}" >> .npmrc; \
    fi && \
    npm set strict-ssl=false && \
    npm ci && \
    chmod -R g=u node_modules

FROM base

ENV HOME_EX=/app
ENV HOME=/app
ENV BRU_BIN="/app/node_modules/@usebruno/cli/bin"

RUN rm -f /etc/apt/sources.list.d/* && \
    echo "deb [arch=amd64] http://archive.ubuntu.com/ubuntu noble main multiverse restricted universe" > /etc/apt/sources.list && \
    echo "deb [arch=amd64] http://archive.ubuntu.com/ubuntu noble-updates main multiverse restricted universe" >> /etc/apt/sources.list && \
    echo "deb [arch=amd64] http://archive.ubuntu.com/ubuntu noble-backports main restricted universe multiverse" >> /etc/apt/sources.list && \
    echo "deb [arch=amd64] http://security.ubuntu.com/ubuntu noble-security main multiverse restricted universe" >> /etc/apt/sources.list

RUN apt-get update && apt-get upgrade -y && apt-get install -y --no-install-recommends \
    unzip \
    nano \
    file \
    jq \
    inotify-tools \
    && rm -rf /var/lib/apt/lists/*

COPY --from=s5cmd --chmod=755 /s5cmd /usr/local/bin/s5cmd

# Playwright image ships yarn 1.22.22 (CVE-2025-9308, no newer 1.x). Runner does not use it.
RUN npm uninstall -g yarn >/dev/null 2>&1 || true; \
    rm -rf /usr/lib/node_modules/yarn /usr/bin/yarn /usr/bin/yarnpkg

RUN groupadd -g 1007 runner && \
    useradd -u 1007 -g runner -m -d "$HOME_EX" runner && \
    mkdir -p "$HOME_EX" && \
    chown -R runner:runner "$HOME_EX"

WORKDIR $HOME_EX

COPY package.json package-lock.json .npmrc ./
COPY --chown=runner:runner --chmod=755 scripts/ /scripts/
COPY --chown=runner:runner scripts/runtimes/playwright-setup.sh /scripts/runtime-setup.sh
COPY --chown=runner:runner --chmod=755 entrypoint.sh /app/entrypoint.sh
COPY --chown=runner:runner --chmod=755 detect-missed-tests.sh /app/detect-missed-tests.sh
COPY --chown=runner:runner --chmod=755 capture-test-list.sh /app/capture-test-list.sh

# Local helper packages that cloned test suites import at runtime, installed as npm "file:"
# dependencies (see package.json). The resulting node_modules/atp-b3-trace symlink is why
# runtime-setup.sh also copies packages/ alongside node_modules: see its comment for why.
COPY packages/ ./packages/

# Owner and mode are already final here, so the next layer does not have to touch node_modules.
COPY --from=deps --chown=1007:0 /app/node_modules ./node_modules

# chgrp 0 + g=u supports OpenShift restricted-v2 (arbitrary UID, always gid 0)
# while Kubernetes can still run the container as USER 1007 via owner perms.
# The content of node_modules is pruned from find: chown/chmod here would store
# a full second copy of it (~660MB) in this layer.
# Group-writable /etc/passwd lets the entrypoint register the arbitrary UID.
# Microsoft Edge is not bundled in the official Playwright Docker image.
RUN npm set strict-ssl=false && \
    npm init -y && \
    npx playwright install msedge && \
    rm -rf /var/lib/apt/lists/* "$HOME_EX/.npm" && \
    find /app /scripts -path '/app/node_modules/*' -prune -o ! -type l \
      -exec chown runner:0 {} + -exec chmod g=u {} + && \
    chmod g+rx /app /scripts && \
    chgrp 0 /etc/passwd && \
    chmod g=u /etc/passwd

USER 1007

ENTRYPOINT ["/app/entrypoint.sh"]