# lyngpacks - Auto-detecting buildpacks for container images
# Built by miget.com - https://miget.com
# Uses miget/container-os which comes with dockerd out of the box

FROM miget/container-os:latest

# Install only packages not already in container-os + yq for YAML parsing
ARG TARGETARCH
RUN apt-get update && apt-get install -y --no-install-recommends \
    git \
    jq \
    openssh-client \
    unzip \
    && rm -rf /var/lib/apt/lists/* \
    && curl -sL https://github.com/mikefarah/yq/releases/latest/download/yq_linux_${TARGETARCH} -o /usr/local/bin/yq \
    && chmod +x /usr/local/bin/yq

COPY --from=moby/buildkit:v0.35.2@sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c /usr/bin/buildkitd /usr/bin/buildkit-runc /usr/bin/

# Configure Docker daemon with IPv6 support
COPY etc/docker/daemon.json /etc/docker/daemon.json

# Copy buildpack files and make executable
WORKDIR /buildpack
COPY bin/ /buildpack/bin/
COPY lib/ /buildpack/lib/
COPY LICENSE *.md /buildpack/
RUN chmod +x /buildpack/bin/* /buildpack/lib/*

# Set buildpack directory
ENV BUILDPACK_DIR=/buildpack
ENV PORT=5000
ARG LYNGPACKS_VERSION=""
# Old name, kept for existing readers
ARG MIGETPACKS_VERSION=""
ENV LYNGPACKS_VERSION=${LYNGPACKS_VERSION:-$MIGETPACKS_VERSION}
ENV MIGETPACKS_VERSION=${LYNGPACKS_VERSION}

# Create workspace
WORKDIR /workspace

# Entry point for Shipwright
ENTRYPOINT ["/buildpack/bin/entrypoint"]
