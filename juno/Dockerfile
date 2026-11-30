ARG UPSTREAM_VERSION
FROM nethermind/juno:${UPSTREAM_VERSION}

ARG NODE_STATUS_TOOLS_URL=https://github.com/dappnode/staker-package-scripts/releases/download/v0.1.3/node_status_tools.sh

# Install required tools (wget + zstd for the snapshot, curl + jq for the healthcheck) in one layer before cleaning up
RUN apt-get update && \
    apt-get install -y --no-install-recommends wget zstd curl jq && \
    rm -rf /var/lib/apt/lists/*

# Create juno data directory
RUN mkdir -p /var/lib/juno

# Add the entrypoint
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# Healthcheck that prints the node status report
ADD ${NODE_STATUS_TOOLS_URL} /etc/profile.d/node_status_tools.sh
COPY node-status.sh /usr/local/bin/node-status
RUN chmod 0644 /etc/profile.d/node_status_tools.sh && chmod 0755 /usr/local/bin/node-status

ENTRYPOINT ["/entrypoint.sh"]
