# Magnesium in a container.
#
#   docker build -t magnesium .
#   docker run --rm -v "$PWD":/work magnesium run examples/hello.mg
#
# Build stage: a C compiler is needed only to build the Magnesium compiler itself.
# The test suite runs here, natively on Linux.
FROM alpine:3.20 AS build
RUN apk add --no-cache build-base
WORKDIR /src
COPY Makefile ./
COPY src src
COPY lib lib
COPY tests tests
COPY examples examples
RUN make && make test && make install PREFIX=/opt/magnesium

# Final image: just the compiler and its standard library. Programs it builds
# need no toolchain, no linker and no C library.
FROM alpine:3.20
COPY --from=build /opt/magnesium /usr/local
WORKDIR /work
ENTRYPOINT ["magnesium"]
CMD ["help"]
