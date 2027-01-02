FROM ubuntu:24.04@sha256:541f4bc68ba6724c7bbf055e3f8e9fd1be134f690a5521a22e7904249ed82f09 AS verified
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    build-essential ca-certificates curl git pkg-config libgmp-dev libev-dev libffi-dev \
    python3 perl patch unzip rsync m4 bzip2 file libpcre2-dev zlib1g-dev xz-utils
USER ubuntu
WORKDIR /home/ubuntu
RUN curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 \
    https://github.com/ocaml/opam/releases/download/2.6.1/opam-2.6.1-x86_64-linux -o opam \
    && echo 'b533d393a6967150d6ef41cb3d71e147e93ecbabeb59e921aa412c0ae79ebe3d  opam' | sha256sum -c - \
    && chmod 755 opam
ENV PATH="/home/ubuntu:$PATH" OPAMJOBS=3 EIO_BACKEND=posix
COPY --chown=ubuntu:ubuntu . /home/ubuntu/src/
WORKDIR /home/ubuntu/src
RUN bash scripts/ci/linux-install.sh

# Export the three inventories and three verification reports only.
FROM scratch AS records
COPY --from=verified /home/ubuntu/inventory/installed.json /installed.json
COPY --from=verified /home/ubuntu/inventory/native.cdx.json /native.cdx.json
COPY --from=verified /home/ubuntu/inventory/native-images.txt /native-images.txt
COPY --from=verified /home/ubuntu/inventory/opam.txt /opam.txt
COPY --from=verified /home/ubuntu/inventory/opam-audit.txt /opam-audit.txt
COPY --from=verified /home/ubuntu/inventory/starter-notices.txt /starter-notices.txt

# Explicit local review only. Never export the switch, source or runtime environment.
FROM records AS review
COPY --from=verified /home/ubuntu/prefix/ /prefix/
COPY --from=verified /home/ubuntu/native/ /native/

# The default and hosted target exports just the six evidence files.
FROM records AS inventory
