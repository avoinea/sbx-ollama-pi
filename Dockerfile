# syntax=docker/dockerfile:1

FROM docker/sandbox-templates:shell

USER root

# Install dependencies for Ollama, nvm and Python
RUN apt-get update \
    && apt-get install -y curl ca-certificates gnupg zstd libatomic1 iptables \
    && apt-get install -y python3 python3-venv python3-dev python3-pip python-is-python3 \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Smoke-test Python: `python` alias must exist and venv (with a working pip) must be usable.
# The base image ships python3 without the venv/ensurepip packages, so this catches a regression early.
RUN python --version \
    && python -m venv /tmp/venv-check \
    && /tmp/venv-check/bin/pip --version \
    && rm -rf /tmp/venv-check

# The base image ships uv but not its uvx shim; link it so `uvx <tool>` works.
RUN ln -sf /usr/local/bin/uv /usr/local/bin/uvx && uvx --version

# Install Ollama for local model serving (supports local models and cloud models like deepseek-v4.1-flash:1017-cloud)
RUN curl -fsSL https://ollama.com/install.sh | sh

# Opt-in T3 Connect: the helpers that make T3's managed cloudflared tunnel work
# through the sandbox proxy. Installing them enables nothing: sbx-t3-connect
# starts no process, adds no rule and writes no export until it is invoked.
ARG SBX_T3_TOOLS=v0.2.0
ARG SBX_T3_TOOLS_SHA256=feb37aec687a0fbb16cca7bdd481edae31c2b0859f31d166090e3fedd68524b6
RUN set -eu; \
    curl -fsSL -o /tmp/tools.tgz \
      "https://github.com/avoinea/sbx-t3-tools/releases/download/${SBX_T3_TOOLS}/sbx-t3-tools-${SBX_T3_TOOLS#v}.tar.gz"; \
    echo "${SBX_T3_TOOLS_SHA256}  /tmp/tools.tgz" | sha256sum -c -; \
    tar -xzf /tmp/tools.tgz -C /tmp; \
    sh "/tmp/sbx-t3-tools-${SBX_T3_TOOLS#v}/sandbox/install.sh"; \
    rm -rf /tmp/tools.tgz "/tmp/sbx-t3-tools-${SBX_T3_TOOLS#v}"

# The helpers must stay inert: no http2 export and no helper process at build time.
RUN ! grep -q TUNNEL_TRANSPORT_PROTOCOL /etc/sandbox-persistent.sh \
    && ! pgrep -f "dns-shim\.py" \
    && sbx-t3-connect --help > /dev/null

USER agent

# Clear base image npm prefix config so nvm manages per-version globals
ARG NODE_DEFAULT=22
ENV NVM_DIR=/home/agent/.nvm
ENV NPM_CONFIG_PREFIX=

# Install nvm with Node.js 22 and 24 (default: 22, override with --build-arg NODE_DEFAULT=24)
RUN unset NPM_CONFIG_PREFIX \
    && rm -f "$HOME/.npmrc" 2>/dev/null || true \
    && curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.7/install.sh | bash \
    && . "$NVM_DIR/nvm.sh" \
    && nvm install 22 \
    && nvm install 24 \
    && nvm alias default "${NODE_DEFAULT}" \
    && nvm use 22 \
    && npm install -g --ignore-scripts @earendil-works/pi-coding-agent@latest \
    && nvm use 24 \
    && npm install -g --ignore-scripts @earendil-works/pi-coding-agent@latest \
    && nvm use default

# Make the nvm-installed CLIs reachable from non-interactive shells.
# nvm only exports PATH from ~/.bashrc/nvm.sh, so `sh -lc` (what T3 and most
# agents use to spawn providers) never sees them. ~/.local/bin is already
# first on the image PATH, so link pi and t3 there instead.
RUN . "$NVM_DIR/nvm.sh" \
    && nvm use default \
    && npm install -g t3 \
    && mkdir -p "$HOME/.local/bin" \
    && NODE_BIN="$(dirname "$(nvm which default)")" \
    && ln -sf "$NODE_BIN/pi" "$HOME/.local/bin/pi" \
    && ln -sf "$NODE_BIN/t3" "$HOME/.local/bin/t3" \
    && sh -lc 'pi --version && t3 --version'

# Pre-create pi config so thinking works with ollama launch pi
# ollama launch pi does NOT set defaultThinkingLevel, reasoning:true, or thinkingLevelMap,
# so we pre-seed them. ollama launch pi merges into these files (preserving our fields) on each run.
# Users can override anything by placing a .pi/agent/ directory in the project root (workspace).
RUN mkdir -p /home/agent/.pi/agent/skills
COPY --chown=agent:agent settings.json /home/agent/.pi/agent/settings.json
COPY --chown=agent:agent models.json   /home/agent/.pi/agent/models.json

# Bundle the workflow skills (grill-me, handoff, review) in the user skills dir.
# A project .pi/agent/skills/ in the workspace is merged on top at startup.
COPY --chown=agent:agent skills/ /home/agent/.pi/agent/skills/

# Auto-launch pi via Ollama in interactive shells
# - If .pi/agent/ exists in the sbx workspace ($WORKSPACE_DIR), it merges into ~/.pi/agent/ (overrides pre-seeded files)
# - Local Ollama: starts ollama serve, runs ollama signin if needed, then launches pi
# - Remote Ollama (OLLAMA_HOST set): skips local server/signin, updates baseUrl in models.json
# - defaultThinkingLevel (max) and reasoning:true are pre-seeded in settings.json/models.json
# - PI_THINKING env var overrides defaultThinkingLevel in settings.json (only if set)
# Override model with: sbx run -e PI_MODEL=minimax-m3:cloud ...
# Override thinking with: sbx run -e PI_THINKING=high ...
# Use remote Ollama: sbx run -e OLLAMA_HOST=http://host.docker.internal:11434 ...
# Customize pi: place .pi/agent/ directory in project root (models.json, settings.json, skills/, ...)
RUN printf '\n\
# Auto-launch pi coding agent (via Ollama) in interactive shells\n\
if [[ $- == *i* ]] && command -v pi &> /dev/null; then\n\
    if [[ -n "$WORKSPACE_DIR" && -d "$WORKSPACE_DIR/.pi/agent" ]]; then\n\
        cp -r "$WORKSPACE_DIR/.pi/agent/." "$HOME/.pi/agent/"\n\
    fi\n\
    if [[ -z "$OLLAMA_HOST" ]]; then\n\
        ollama serve &>/dev/null & sleep 2\n\
        if [[ ! -f "$HOME/.ollama/id_ed25519" ]]; then\n\
            ollama signin\n\
        fi\n\
    else\n\
        sed -i "s|\"baseUrl\"[[:space:]]*:[[:space:]]*\"[^\"]*\"|\"baseUrl\": \"${OLLAMA_HOST%%/}/v1\"|" "$HOME/.pi/agent/models.json" 2>/dev/null\n\
    fi\n\
    if [[ -n "$PI_THINKING" ]]; then\n\
        sed -i "s/\"defaultThinkingLevel\"[[:space:]]*:[[:space:]]*\"[^\"]*\"/\"defaultThinkingLevel\": \"$PI_THINKING\"/" "$HOME/.pi/agent/settings.json" 2>/dev/null\n\
    fi\n\
    ollama launch pi --model="${PI_MODEL:-deepseek-v4.1-flash:1017-cloud}" --yes\n\
fi\n' >> ~/.bashrc

# Point the empty ~/workspace at the mounted workspace (see the block below).
USER root
RUN printf '\n\
# Point ~/workspace at the real workspace. The base image leaves this directory\n\
# empty and sbx mounts the host directory at its own absolute path, so tools\n\
# that default to ~/workspace (T3 Code, VS Code) would open nothing.\n\
if [ -n "${WORKSPACE_DIR:-}" ] && [ -d "$HOME/workspace" ] && [ ! -L "$HOME/workspace" ] && [ -z "$(ls -A "$HOME/workspace" 2>/dev/null)" ]; then\n\
  rmdir "$HOME/workspace" 2>/dev/null && ln -s "$WORKSPACE_DIR" "$HOME/workspace"\n\
fi\n' >> /etc/sandbox-persistent.sh

USER agent
