ARG UV_VERSION=0.13.8
FROM ghcr.io/astral-sh/uv:${UV_VERSION} AS uv

FROM node:22-trixie-slim
ARG DEBIAN_FRONTEND=noninteractive
WORKDIR /src
RUN apt-get update \
 && apt-get install --yes --no-install-recommends ca-certificates curl git \
 && rm -rf /var/lib/apt/lists/*
RUN mkdir -p -m 755 /etc/apt/keyrings \
 && curl --fail --silent --show-error --location \
      --output /etc/apt/keyrings/githubcli-archive-keyring.gpg \
      https://cli.github.com/packages/githubcli-archive-keyring.gpg \
 && chmod 644 /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list \
 && apt-get update \
 && apt-get install --yes --no-install-recommends gh \
 && rm -rf /var/lib/apt/lists/*
RUN git config --system credential.https://github.com.helper '!gh auth git-credential' \
 && git config --system --add url.https://github.com/.insteadOf git@github.com: \
 && git config --system --add url.https://github.com/.insteadOf ssh://git@github.com/
COPY --from=uv /uv /uvx /usr/local/bin/
ARG PACKAGES=""
RUN if [ -n "$PACKAGES" ]; then \
      apt-get update \
      && apt-get install --yes --no-install-recommends $PACKAGES \
      && rm -rf /var/lib/apt/lists/*; \
    fi
ENV SHELL=/bin/bash
ARG CLAUDE_CODE_VERSION=latest
RUN npm install -g @anthropic-ai/claude-code@${CLAUDE_CODE_VERSION}
COPY container-instructions.md /etc/claude-code/CLAUDE.md
COPY gh-token.sh /usr/local/lib/claude-code/gh-token.sh
RUN echo '. /usr/local/lib/claude-code/gh-token.sh' >> /etc/bash.bashrc
CMD ["bash", "-c", ". /usr/local/lib/claude-code/gh-token.sh; claude; exec bash"]
