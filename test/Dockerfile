# test/Dockerfile — plain build + run of ANGIE itself from the LOCAL patched
# source tree (NOT a module against an upstream nginx — there is no
# --add-module here). The build context is the repo root; we COPY the exact set
# of source dirs configure needs and run Angie's own configure/make/install.
#
# The analysis/test target is core: src/http/ngx_http_request.c, function
# ngx_http_get_stats_zone() (the rlock fast-path patch). The runtime harness
# test/run.sh boots this image and drives test/cases/*.sh against it over HTTP.
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

# Build deps: pcre2 (--with-pcre), zlib, openssl (--with-http_ssl_module),
# plus a C toolchain. curl/ca-certificates are for the in-image smoke checks.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        ca-certificates curl gcc make libc-dev \
        libpcre2-dev zlib1g-dev libssl-dev; \
    rm -rf /var/lib/apt/lists/*

# Copy the LOCAL Angie source. configure reads auto/, src/, conf/ and the
# top-level `configure` script; conf/ is also what `make install` lays down at
# the prefix. man/ is needed because the default `make` target builds the
# manpage (auto/install: NGX_MAN=man/angie.8) and `make install` installs it;
# html/ is installed by `make install` too. .dockerignore keeps the Darwin
# objs/ and tmp/ out of the context.
WORKDIR /usr/src/angie
COPY auto      ./auto
COPY conf      ./conf
COPY src       ./src
COPY man       ./man
COPY html      ./html
COPY configure ./configure

# Configure + build + install Angie. This is the configure line verified to
# build clean with -Werror; the api module and status_zone are built by default
# (only --without-http_api_module would drop them), so no extra flag is needed.
RUN set -eux; \
    ./configure \
        --prefix=/etc/angie \
        --sbin-path=/usr/sbin/angie \
        --conf-path=/etc/angie/angie.conf \
        --pid-path=/run/angie.pid \
        --error-log-path=/var/log/angie/error.log \
        --http-log-path=/var/log/angie/access.log \
        --modules-path=/usr/lib/angie/modules \
        --with-http_v2_module \
        --with-http_ssl_module \
        --with-pcre; \
    make -j"$(nproc)"; \
    test -f objs/angie; \
    make install; \
    /usr/sbin/angie -V 2>&1; \
    mkdir -p /var/log/angie

# Install the test config at the configured conf path.
COPY test/conf/angie.conf /etc/angie/angie.conf

EXPOSE 80
STOPSIGNAL SIGQUIT
# Foreground so the container lifecycle tracks the master process.
CMD ["angie", "-g", "daemon off;"]
