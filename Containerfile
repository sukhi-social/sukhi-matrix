# syntax=docker/dockerfile:1.7
# SPDX-License-Identifier: AGPL-3.0-or-later
#
#   podman build -t sukhi-matrix .
#
# The Alpine the runtime stands on has to be the one `elixir:1.20-alpine` is
# on: the release carries that image's ERTS, built against its libraries.
ARG ALPINE_VERSION=3.25

# The sara rules program, asked as a shadow of polyjuice_util's rules. Its own
# test runs first, so an image never carries a binary that answers wrong.
FROM docker.io/library/elixir:1.20-alpine AS sara
RUN apk add --no-cache build-base
COPY sara/matrix/runtime /sara/runtime
RUN rm -rf /sara/runtime/_build && sh /sara/runtime/test.sh

FROM docker.io/library/elixir:1.20-alpine AS build
ARG ALPINE_VERSION
RUN test "$(cut -d. -f1,2 /etc/alpine-release)" = "$ALPINE_VERSION"
RUN apk add --no-cache build-base git
WORKDIR /repo
ENV MIX_ENV=prod
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock ./
RUN mix deps.get --only prod
COPY config config
RUN mix deps.compile
COPY lib lib
COPY priv priv
RUN mix release

FROM docker.io/library/alpine:${ALPINE_VERSION}
RUN apk add --no-cache libstdc++ openssl ncurses-libs lksctp-tools ca-certificates
WORKDIR /app
COPY --from=sara /sara/runtime/_build/matrix-stateres /opt/sukhi/bin/matrix-stateres
COPY --from=build /repo/_build/prod/rel/sukhi_matrix ./
COPY --chmod=0755 rel/entrypoint.sh /app/entrypoint.sh
# MATRIX_SARA_BIN= (empty) turns the shadow off.
ENV MATRIX_SARA_BIN=/opt/sukhi/bin/matrix-stateres \
    RELEASE_DISTRIBUTION=none \
    RELEASE_TMP=/tmp
USER 10002:10002
EXPOSE 4000
CMD ["/app/entrypoint.sh"]
