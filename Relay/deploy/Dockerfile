# moonlid-relay, built on Linux. Build from the Relay folder:
#   docker build -f deploy/Dockerfile -t moonlid-relay .
# It serves plain WebSockets on 8787; put TLS in front (deploy/Caddyfile, or
# Fly.io's edge with deploy/fly.toml). Builds for the machine's architecture.
ARG SWIFT_IMAGE=swift:6.2-noble
FROM ${SWIFT_IMAGE} AS build
WORKDIR /src
COPY Kit Kit
COPY Server Server
RUN swift build -c release --package-path Server --product moonlid-relay --static-swift-stdlib \
 && install -D -m 0755 "$(swift build -c release --package-path Server --show-bin-path)/moonlid-relay" /out/moonlid-relay

FROM ubuntu:24.04
# libcurl (with HTTP/2) and the CA certificates: the binary links
# FoundationNetworking, whose URLSession the optional APNs provider for agent
# alerts uses. The relay needs them to start even with push off.
RUN apt-get update \
 && apt-get install -y --no-install-recommends libcurl4t64 ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --no-create-home --shell /usr/sbin/nologin moonlid-relay \
 && mkdir -p /var/lib/moonlid-relay && chown moonlid-relay /var/lib/moonlid-relay
COPY --from=build /out/moonlid-relay /usr/local/bin/moonlid-relay
USER moonlid-relay
EXPOSE 8787
ENTRYPOINT ["/usr/local/bin/moonlid-relay", "--host", "0.0.0.0", "--port", "8787", \
            "--revocations", "/var/lib/moonlid-relay/revocations"]
