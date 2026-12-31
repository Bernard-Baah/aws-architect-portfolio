# Build: a static Go binary.
FROM golang:1.26 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /manager ./cmd

# Run: distroless, no shell or package manager, non-root.
FROM gcr.io/distroless/static-debian12:nonroot
LABEL org.opencontainers.image.source=https://github.com/Bernard-Baah/aws-architect-portfolio
LABEL org.opencontainers.image.description="Tenant operator: one Tenant object becomes a namespace with the platform's guardrails"
COPY --from=build /manager /manager
USER 65532:65532
ENTRYPOINT ["/manager"]
