# Multi-stage static Linux container build for zig-search.
# Usage: docker build -t zig-search:latest .
FROM alpine:3.21 AS builder

ARG ZIG_VERSION=0.17.0-dev.1857+3c46da14d
ARG TARGETARCH=amd64

RUN apk add --no-cache curl xz tar
RUN ARCH=$([ "$TARGETARCH" = "arm64" ] && echo "aarch64" || echo "x86_64") && \
    curl -fsSL "https://ziglang.org/builds/zig-${ARCH}-linux-${ZIG_VERSION}.tar.xz" | \
    tar -xJ -C /usr/local --strip-components=1

WORKDIR /src
COPY . .
RUN ARCH=$([ "$TARGETARCH" = "arm64" ] && echo "aarch64" || echo "x86_64") && \
    zig build install -Doptimize=ReleaseFast -Dtarget=${ARCH}-linux-musl -j2

FROM scratch
COPY --from=builder /src/zig-out/bin/zig-search /usr/local/bin/zig-search
EXPOSE 8108
VOLUME ["/data"]
ENTRYPOINT ["/usr/local/bin/zig-search"]
CMD ["serve", "/data", "--host", "0.0.0.0", "--port", "8108"]
