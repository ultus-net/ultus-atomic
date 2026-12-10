# ultus-atomic image definition.
#
# Layout follows the Universal Blue image-template
# (https://github.com/ublue-os/image-template): a ctx stage exposes the build
# scripts to one RUN, and a build script performs the installs.
#
# The base is Fedora's own bootc image rather than a Universal Blue desktop
# image. Fedora signs the kernel and its modules, so a Secure Boot machine
# trusts the whole chain with no per-machine MOK enrollment, and the base
# carries no desktop environment to strip (#59). Every package the image needs
# is named in a manifest under manifests/; the desktop's set is
# manifests/packages-desktop.txt, the rest is the headless baseline, and the
# desktop's files live under modules/desktop/.

# Allow build scripts to be referenced without being copied into the final image.
FROM scratch AS ctx
COPY build /build
COPY manifests /manifests
COPY overlay /overlay
COPY modules/desktop /modules/desktop

# The base floats on the latest tag. A weekly scheduled build rebuilds from the
# newest Fedora base and promotes on green (#195). The registry is fixed in name
# only: quay drops the previous daily digest, Fedora's registry keeps it.
# tests/test-static.sh asserts the repository and tag. DL3007 asks for a release
# pin; that is the pin this design rejects (#195).
# hadolint ignore=DL3007
FROM registry.fedoraproject.org/fedora-bootc:latest

RUN --mount=type=bind,from=ctx,source=/,target=/ctx \
    --mount=type=cache,dst=/var/cache \
    --mount=type=cache,dst=/var/log \
    --mount=type=tmpfs,dst=/tmp \
    bash /ctx/build/common.sh

# Verify the final image and contents are correct.
RUN bootc container lint
