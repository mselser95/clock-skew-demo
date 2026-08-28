# One image, four binaries, plus the clock injector the demo MEASURES in
# step 2 before it decides whether to use it.
#
# Pins, and why each one matters here:
#
#   golang:1.26.5-alpine  A Go toolchain version is load-bearing in this
#                             demo and nowhere else: step 2 asks whether an
#                             LD_PRELOAD clock injector reaches a Go program,
#                             and the answer depends on how the Go RUNTIME
#                             reads the clock. That is a property of the
#                             toolchain, so a floating `golang:alpine` would
#                             let a `docker pull` silently change the thing
#                             being measured.
#
#   alpine:3.22               The runtime, and the source of libfaketime.
#                             The demo prints the libfaketime package version
#                             it actually got (`apk info -v`) rather than
#                             pinning a version here and trusting it: an apk
#                             pin that no longer resolves fails the build, and
#                             a printed version fails nothing but is always
#                             true.
FROM golang:1.26.5-alpine AS build
WORKDIR /src
COPY go.mod ./
COPY internal ./internal
COPY cmd ./cmd
# CGO off: a static binary. Deliberate, and step 2 says so out loud -- a
# statically linked program does not consult LD_PRELOAD at all, which is one
# of the two independent reasons the injector cannot reach it.
ENV CGO_ENABLED=0
RUN go build -trimpath -o /out/cs-store    ./cmd/store    && \
    go build -trimpath -o /out/cs-writer   ./cmd/writer   && \
    go build -trimpath -o /out/cs-replay   ./cmd/replay   && \
    go build -trimpath -o /out/cs-nowprobe ./cmd/nowprobe

# A second, dynamically linked build of the probe ONLY. Without it the step-2
# measurement would be confounded: "libfaketime did not move the Go binary"
# would have the boring explanation "because it is static" and would say
# nothing about Go's clock. This one DOES load libfaketime, so if the delta is
# still zero the reason is the runtime, not the linker.
FROM golang:1.26.5-alpine AS build-dynamic
WORKDIR /src
COPY go.mod ./
COPY cmd/nowprobe ./cmd/nowprobe
RUN apk add --no-cache gcc musl-dev >/dev/null
ENV CGO_ENABLED=1
# -linkmode=external is not decoration. CGO_ENABLED=1 ALONE still produces a
# static binary here, because cmd/nowprobe contains no cgo and Go links
# statically when it can -- the first version of this stage did exactly that,
# `ldd` said "Not a valid dynamic program", and the measurement it exists to
# support would have been confounded by the linker instead of controlled for
# it. Forcing the external linker is what makes this binary actually consult
# LD_PRELOAD.
RUN go build -trimpath -ldflags '-linkmode=external' -o /out/cs-nowprobe-dynamic ./cmd/nowprobe

FROM alpine:3.22
RUN apk add --no-cache libfaketime coreutils >/dev/null
COPY --from=build /out/ /usr/local/bin/
COPY --from=build-dynamic /out/ /usr/local/bin/
ENTRYPOINT []
