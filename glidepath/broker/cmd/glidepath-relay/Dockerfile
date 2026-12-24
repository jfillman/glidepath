# Build context is glidepath/broker/:
#   docker build -f cmd/glidepath-relay/Dockerfile -t ghcr.io/<owner>/glidepath-relay:latest .
# Cross-compiles on the build host: the fleet runs arm64 and amd64 clusters, so CI pushes both (broker-image-ci.yaml).
FROM --platform=$BUILDPLATFORM golang:1.27-alpine AS build
ARG TARGETOS
ARG TARGETARCH
WORKDIR /src
COPY go.mod ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -o /out/glidepath-relay ./cmd/glidepath-relay

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/glidepath-relay /glidepath-relay
USER nonroot:nonroot
ENTRYPOINT ["/glidepath-relay"]
