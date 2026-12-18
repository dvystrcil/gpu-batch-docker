# GPU batch lane images (homelab#1935).
#
#   base     ubuntu:26.04 + python3 + psql: what every image starts from.
#   runner   base + the gpu_batch runner (stdlib Python). Not published on its own
#            until a second workload needs it.
#   blender  base + Blender + the runner, published as harbor.sirddail.net/ai/gpu-batch-blender.
#   freecad  base + FreeCAD (freecadcmd, Fasteners, xvfb-run), published as
#            harbor.sirddail.net/ai/gpu-batch-freecad. CPU-only.
#   prusaslicer  base + PrusaSlicer (Flathub build, run without flatpak),
#            published as harbor.sirddail.net/ai/gpu-batch-prusaslicer. CPU-only.
#   orcaslicer  base + OrcaSlicer (Flathub build, run without flatpak),
#            published as harbor.sirddail.net/ai/gpu-batch-orcaslicer. CPU-only.
#
# A new workload (ffmpeg, PyTorch, ...) is another `FROM base AS <x>` stage, ending
# with the same three COPY lines as the others,
# plus a build step, not a new repo.

# apt reads a pinned Ubuntu snapshot, never the live mirror (homelab#1981, D-051;
# design and tests: dvystrcil/homelab architecture/apt-snapshot-image-builds.md).
# A mirror mid-sync can't fail a build, and the package set depends on
# APT_SNAPSHOT, not on the minute the build ran.
#   - The pin is the repository itself: ubuntu.sources' URIs point at
#     <APT_SNAPSHOT_BASE>/<APT_SNAPSHOT>/. Not `--snapshot` or `Snapshot:`: those
#     still fetch the live mirror alongside the snapshot (the doc's trap 1).
#   - Every `apt-get update` is `--error-on=any -o Acquire::Retries=3`. Without
#     --error-on=any an unreachable source is a warning, apt keeps going on
#     whatever lists it has, and the error surfaces later or not at all.
#   - APT_SNAPSHOT is written once, here. The weekly bump job edits this line.
#   - APT_SNAPSHOT_BASE defaults to snapshot.ubuntu.com direct (local and
#     GitHub-hosted builds). In-cluster CI passes the apt-cacher-ng form,
#     http://apt-cacher-ng.arc-runner.svc.cluster.local:3142/HTTPS///snapshot.ubuntu.com/ubuntu.
#     The URL names the cache, so if the cache is down the build fails; nothing
#     falls back to the live mirror or to the snapshot direct on its own. To
#     build direct, set the repository variable APT_SNAPSHOT_BASE (build.yaml).
#   - The pin is for the build only. ubuntu-snapshot keeps the stock
#     ubuntu.sources at /etc/apt/ubuntu.sources.orig (outside sources.list.d, so
#     apt ignores it), and every final stage moves it back after its last apt
#     step and drops the lists: a shipped image's apt reads archive.ubuntu.com,
#     never the CI cache or the snapshot.
#   - Every stage that runs apt is FROM ubuntu-snapshot, or FROM a stage that is
#     (tests/test_apt_snapshot.py). bin/apt-snapshot-test.sh proves it builds with
#     the live mirror blocked and fails clearly with the snapshot source blocked.
ARG APT_SNAPSHOT=20261215T070000Z
ARG APT_SNAPSHOT_BASE=https://snapshot.ubuntu.com/ubuntu

# TLS bootstrap (the doc's trap 3): ubuntu:26.04 ships no CA certificates, so
# its first HTTPS fetch from the snapshot can't verify the server. Only
# ca-certificates is fetched with a borrowed bundle, from this digest-pinned
# image, passed as Acquire::https::CaInfo (the doc's tested recipe) on a
# build-time mount, so the bundle never lands in a layer. After that, apt uses
# Ubuntu's own bundle. The bundle only authenticates the connection: apt still
# checks every index against the Ubuntu archive key (Signed-By in ubuntu.sources).
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS bootstrap-ca

FROM ubuntu:26.04 AS ubuntu-snapshot
ARG APT_SNAPSHOT
ARG APT_SNAPSHOT_BASE
# The upgrade reaches ubuntu:26.04's own packages. Without it, a snapshot bump
# refreshes only what a stage installs by name: on 2026-12-16 every gpu-batch
# image was on the current snapshot and still carried 52-55 fixable OS CVEs
# (homelab#3053). Every stage below builds FROM this one.
RUN --mount=type=bind,from=bootstrap-ca,source=/etc/ssl/certs/ca-certificates.crt,target=/run/bootstrap-ca.crt \
    cp /etc/apt/sources.list.d/ubuntu.sources /etc/apt/ubuntu.sources.orig \
 && sed -i -E "s|^URIs: .*|URIs: ${APT_SNAPSHOT_BASE}/${APT_SNAPSHOT}/|" /etc/apt/sources.list.d/ubuntu.sources \
 && test "$(grep -c '^URIs: ' /etc/apt/sources.list.d/ubuntu.sources)" -ge 1 \
 && ! grep -rsE '^ *(deb |URIs:).*(archive|security)\.ubuntu\.com' /etc/apt/sources.list /etc/apt/sources.list.d/ \
 && apt-get update --error-on=any -o Acquire::Retries=3 -o Acquire::https::CaInfo=/run/bootstrap-ca.crt \
 && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -o Acquire::https::CaInfo=/run/bootstrap-ca.crt \
 && apt-get install -y --no-install-recommends -o Acquire::https::CaInfo=/run/bootstrap-ca.crt ca-certificates \
 && rm -rf /var/lib/apt/lists/*

# Layer order is for the cache (gpu-batch-docker#27). `base` holds only Ubuntu
# packages, and every tool stage does its big downloads on top of it. Our own
# files (the runner code, LICENSE, sources.json) are copied LAST in each image,
# so a code change or a flathub-bump (which edits sources.json) rebuilds a few
# small layers, never Blender, FreeCAD or the Flathub apps. Never COPY a repo
# file into `base`: it would invalidate every download below it.
FROM ubuntu-snapshot AS base

# psql: the guard's Obico tie-breaker (read-only role, column-level grant).
# ca-certificates: the in-cluster API read of that role's Secret.
# /licenses: each tool stage links its licence texts in here
# (docs/using-the-batch-tools.md, gap 2); Ubuntu's own are /usr/share/doc/*/copyright.
RUN apt-get update --error-on=any -o Acquire::Retries=3 \
 && apt-get install -y --no-install-recommends python3 postgresql-client ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && mkdir -p /licenses
# Our own title/description/version: the ubuntu base's labels would otherwise
# describe these images as "The Ubuntu container image maintained by Canonical".
LABEL org.opencontainers.image.source="https://github.com/dvystrcil/gpu-batch-docker" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.title="gpu-batch-runner" \
      org.opencontainers.image.description="The gpu-batch runner: runs a job's steps, proves its outputs, reports status.json" \
      org.opencontainers.image.version="" \
      org.opencontainers.image.vendor=""
ENV PYTHONPATH=/opt/gpu-batch \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

ENTRYPOINT ["python3", "-m", "gpu_batch.runner"]


FROM base AS runner
# Ship the stock apt sources: the snapshot pin is for the build only (homelab#1981).
# Left in, a runtime apt-get would read the CI runners' apt-cacher-ng (frozen at
# the build snapshot, and unresolvable outside the cluster). Last apt step above.
RUN mv /etc/apt/ubuntu.sources.orig /etc/apt/sources.list.d/ubuntu.sources \
 && rm -rf /var/lib/apt/lists/* \
 && grep -q '^URIs: http://archive.ubuntu.com/' /etc/apt/sources.list.d/ubuntu.sources \
 && ! grep -rsE 'apt-cacher-ng|snapshot\.ubuntu\.com' /etc/apt/sources.list /etc/apt/sources.list.d/

COPY src/gpu_batch /opt/gpu-batch/gpu_batch
COPY LICENSE /licenses/gpu-batch-docker/LICENSE
COPY sources.json /licenses/sources.json
# uid 1000 matches the laptop user that writes job dirs onto the NFS share.
USER 1000:1000


FROM base AS blender

USER root
# X/GL runtime libs Blender links against even in background mode. This is
# the set the 2026-11-05 probe on node-03 needed; nothing more.
RUN apt-get update --error-on=any -o Acquire::Retries=3 \
 && apt-get install -y --no-install-recommends \
      libx11-6 libxi6 libxxf86vm1 libxfixes3 libxrender1 libxkbcommon0 libsm6 libice6 \
      libgl1 libegl1 libglu1-mesa libxext6 xz-utils curl \
 && rm -rf /var/lib/apt/lists/*

# Official tarball, verified against the sha256 blender.org publishes in
# blender-<ver>.sha256. Bump both together.
ARG BLENDER_VERSION=5.3.1
ARG BLENDER_SHA256=32949925325bb85ee4273ea4c05841aa7abad81c5549c1543409f6824bc182fe
RUN set -eux; \
    major_minor="${BLENDER_VERSION%.*}"; \
    curl -fsSL -o /tmp/blender.tar.xz \
      "https://download.blender.org/release/Blender${major_minor}/blender-${BLENDER_VERSION}-linux-x64.tar.xz"; \
    echo "${BLENDER_SHA256}  /tmp/blender.tar.xz" | sha256sum -c -; \
    mkdir -p /opt/blender; \
    tar -xJf /tmp/blender.tar.xz -C /opt/blender --strip-components=1; \
    rm /tmp/blender.tar.xz; \
    test -s /opt/blender/license/license.md; \
    ln -s /opt/blender/license /licenses/blender; \
    ln -s /opt/blender/blender /usr/local/bin/blender; \
    apt-get purge -y curl xz-utils && apt-get autoremove -y && rm -rf /var/lib/apt/lists/*

# compute,utility is all Cycles needs (OptiX/CUDA). No graphics capability,
# no runtimeClassName: verified on node-03.
ENV NVIDIA_DRIVER_CAPABILITIES=compute,utility \
    BLENDER_VERSION=${BLENDER_VERSION}
LABEL org.opencontainers.image.title="gpu-batch-blender" \
      org.opencontainers.image.description="Blender (official build) for headless Cycles renders, under the gpu-batch runner. Licences: /licenses" \
      org.opencontainers.image.licenses="MIT AND GPL-3.0-or-later"

# Ship the stock apt sources: the snapshot pin is for the build only (homelab#1981).
# Left in, a runtime apt-get would read the CI runners' apt-cacher-ng (frozen at
# the build snapshot, and unresolvable outside the cluster). Last apt step above.
RUN mv /etc/apt/ubuntu.sources.orig /etc/apt/sources.list.d/ubuntu.sources \
 && rm -rf /var/lib/apt/lists/* \
 && grep -q '^URIs: http://archive.ubuntu.com/' /etc/apt/sources.list.d/ubuntu.sources \
 && ! grep -rsE 'apt-cacher-ng|snapshot\.ubuntu\.com' /etc/apt/sources.list /etc/apt/sources.list.d/

# Our files last: changing them never invalidates the downloads above.
COPY src/gpu_batch /opt/gpu-batch/gpu_batch
COPY LICENSE /licenses/gpu-batch-docker/LICENSE
COPY sources.json /licenses/sources.json
USER 1000:1000


FROM base AS freecad

# FreeCAD headless (freecadcmd) for the vt350 CAD checks (clashlib, the
# toolhead sweep, derive_stls) with the Fasteners workbench, plus xvfb-run
# for the one GUI-mode export (render_full.sh's export_meshes.py).
# CPU-only: runs on max-01, so no NVIDIA env.
USER root
RUN apt-get update --error-on=any -o Acquire::Retries=3 \
 && apt-get install -y --no-install-recommends \
      xvfb xauth libgl1 libegl1 libglu1-mesa libx11-6 libxext6 libxrender1 libxi6 \
      libxkbcommon0 libxkbcommon-x11-0 libfontconfig1 libdbus-1-3 curl git \
 && rm -rf /var/lib/apt/lists/*

# Official AppImage from the FreeCAD GitHub release, verified against the
# sha256 digest GitHub publishes for that release asset (FreeCAD publishes no
# separate checksum file). Extracted at build time: a pod has no FUSE. The
# extracted tree comes out 0700 (root only); go+rX lets uid 1000 run it.
# The laptop runs this same release (vt350 defaults to the 26.3 AppImage), so
# results match. Bump both together.
ARG FREECAD_VERSION=26.3
ARG FREECAD_SHA256=e2028091b1e4168ce75f62f49e9a6694932f7865911a712efed1368ee96c39b2
# --appimage-extract writes squashfs-root/ into the working directory.
WORKDIR /tmp
RUN set -eux; \
    curl -fsSL -o /tmp/FreeCAD.AppImage \
      "https://github.com/FreeCAD/FreeCAD/releases/download/${FREECAD_VERSION}/FreeCAD_${FREECAD_VERSION}-Linux-x86_64.AppImage"; \
    echo "${FREECAD_SHA256}  /tmp/FreeCAD.AppImage" | sha256sum -c -; \
    chmod +x /tmp/FreeCAD.AppImage; \
    /tmp/FreeCAD.AppImage --appimage-extract >/dev/null; \
    mv /tmp/squashfs-root /opt/freecad; \
    chmod -R go+rX /opt/freecad; \
    test -d /opt/freecad/usr/share/licenses; test -s /opt/freecad/packages.txt; \
    ln -s /opt/freecad/usr/share/licenses /licenses/freecad; \
    rm /tmp/FreeCAD.AppImage; \
    printf '#!/bin/sh\nexec /opt/freecad/AppRun freecadcmd "$@"\n' > /usr/local/bin/freecadcmd; \
    printf '#!/bin/sh\nexec /opt/freecad/AppRun freecad "$@"\n' > /usr/local/bin/freecad; \
    chmod 755 /usr/local/bin/freecadcmd /usr/local/bin/freecad
WORKDIR /

# The AppImage's bundled Python carries 7 critical CVEs that no FreeCAD release
# fixes yet (26.3 and FreeCAD main on 2026-12-18 still lock these versions):
# pillow 12.3.0 (5), certifi 2026.6.17 vendored in pip 26.2.1 (1), and the Rust
# zip crate inside py-rattler 0.25.0 (1). Replace pillow and pip with
# sha256-pinned PyPI wheels, installed offline (--no-index). Remove py-rattler
# and the conda solver plugin that uses it: headless FreeCAD never runs conda.
# Drop this step when FreeCAD's pixi.lock moves past these versions
# (homelab#2544, tests/test_freecad_bundled_cves.py).
ARG FREECAD_PILLOW_VERSION=13.0.0
ARG FREECAD_PILLOW_SHA256=5f56499c1a74d2b862beb0c33b8016f99d095858455df9d21583bbbc1c15b582
ARG FREECAD_PIP_VERSION=26.3.1
ARG FREECAD_PIP_SHA256=5a08f47025d7d2502ca1434017098ba9ad26ab253cbfde8065aa4accc0d22afb
RUN set -eux; \
    pillow=pillow-${FREECAD_PILLOW_VERSION}-cp313-cp313-manylinux_2_27_x86_64.manylinux_2_28_x86_64.whl; \
    pip=pip-${FREECAD_PIP_VERSION}-py3-none-any.whl; \
    curl -fsSL -o "/tmp/$pillow" "https://files.pythonhosted.org/packages/cp313/p/pillow/$pillow"; \
    curl -fsSL -o "/tmp/$pip" "https://files.pythonhosted.org/packages/py3/p/pip/$pip"; \
    echo "${FREECAD_PILLOW_SHA256}  /tmp/$pillow" | sha256sum -c -; \
    echo "${FREECAD_PIP_SHA256}  /tmp/$pip" | sha256sum -c -; \
    /opt/freecad/usr/bin/python -m pip install --no-deps --no-index --no-cache-dir \
      --disable-pip-version-check --root-user-action=ignore "/tmp/$pip" "/tmp/$pillow"; \
    /opt/freecad/usr/bin/python -m pip uninstall -y --disable-pip-version-check \
      --root-user-action=ignore py-rattler conda-rattler-solver; \
    /opt/freecad/usr/bin/python -m pip check; \
    test "$(/opt/freecad/usr/bin/python -c 'import PIL; print(PIL.__version__)')" = "${FREECAD_PILLOW_VERSION}"; \
    ! /opt/freecad/usr/bin/python -c 'import rattler' 2>/dev/null; \
    chmod -R go+rX /opt/freecad; \
    rm "/tmp/$pillow" "/tmp/$pip"

# Fasteners workbench, pinned by commit (git checks the hash); the same
# version the laptop runs, so a model's FSScrew objects rebuild identically.
ARG FASTENERS_REF=V0.5.64-beta
ARG FASTENERS_COMMIT=85a21e2243433e38e8e59e1e29c3d607ea4e3729
RUN set -eux; \
    d=/opt/freecad/usr/Mod/fasteners; \
    git init -q "$d"; \
    git -C "$d" fetch -q --depth 1 https://github.com/shaise/FreeCAD_FastenersWB.git "${FASTENERS_COMMIT}"; \
    git -C "$d" checkout -q FETCH_HEAD; \
    test "$(git -C "$d" rev-parse HEAD)" = "${FASTENERS_COMMIT}"; \
    rm -rf "$d/.git"; \
    test -s "$d/LICENSE"; \
    mkdir -p /licenses/fasteners-workbench; ln -s "$d/LICENSE" /licenses/fasteners-workbench/LICENSE; \
    apt-get purge -y curl git && apt-get autoremove -y && rm -rf /var/lib/apt/lists/*

# FREECAD_APPIMAGE / FREECADCMD are what vt350's clashlib and sweep read, so
# they run unchanged.
ENV FREECAD_APPIMAGE=/opt/freecad/AppRun \
    FREECADCMD=/usr/local/bin/freecadcmd \
    FREECAD_VERSION=${FREECAD_VERSION} \
    FASTENERS_REF=${FASTENERS_REF}
LABEL org.opencontainers.image.title="gpu-batch-freecad" \
      org.opencontainers.image.description="FreeCAD (official AppImage) + Fasteners workbench for headless CAD jobs, under the gpu-batch runner. Licences: /licenses" \
      org.opencontainers.image.licenses="MIT AND LGPL-2.1-or-later"

# Ship the stock apt sources: the snapshot pin is for the build only (homelab#1981).
# Left in, a runtime apt-get would read the CI runners' apt-cacher-ng (frozen at
# the build snapshot, and unresolvable outside the cluster). Last apt step above.
RUN mv /etc/apt/ubuntu.sources.orig /etc/apt/sources.list.d/ubuntu.sources \
 && rm -rf /var/lib/apt/lists/* \
 && grep -q '^URIs: http://archive.ubuntu.com/' /etc/apt/sources.list.d/ubuntu.sources \
 && ! grep -rsE 'apt-cacher-ng|snapshot\.ubuntu\.com' /etc/apt/sources.list /etc/apt/sources.list.d/

# Our files last: changing them never invalidates the downloads above.
COPY src/gpu_batch /opt/gpu-batch/gpu_batch
COPY LICENSE /licenses/gpu-batch-docker/LICENSE
COPY sources.json /licenses/sources.json
USER 1000:1000


# PrusaSlicer for the vt350 slice checks (vt350#70's slice-check.py). Linux
# builds ship only through Flathub (the GitHub releases carry no Linux
# AppImage since 2.9), so this throwaway stage installs Flathub's build with
# flatpak and the final stage copies just its files. Nothing runs through
# flatpak/bwrap at runtime: bwrap needs user namespaces, which a pod's
# seccomp profile refuses.
#
# Both pins are ostree commits, i.e. content hashes of the whole tree, so
# they are the integrity check. They are the commits the laptop runs
# (`flatpak info com.prusa3d.PrusaSlicer` / `org.gnome.Platform//50`), so a
# cluster slice is byte-comparable with a laptop slice. Bump all four
# together; Renovate can't see Flathub.
FROM ubuntu-snapshot AS prusaslicer-fetch
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ARG PRUSASLICER_VERSION=2.9.8
ARG PRUSASLICER_COMMIT=1e56c9157b538e72cbe2ba68ef8207deb7a37faef3c27a1d7bb760d4ff592bfa
ARG GNOME_RUNTIME=50
ARG GNOME_RUNTIME_COMMIT=c82961acd1b26075a73bb98ccffcbee2f6d7ce52bbd0888bdf616b0b073e06a0
RUN apt-get update --error-on=any -o Acquire::Retries=3 \
 && apt-get install -y --no-install-recommends flatpak ca-certificates \
 && rm -rf /var/lib/apt/lists/*
RUN set -eux; \
    app=app/com.prusa3d.PrusaSlicer/x86_64/stable; \
    rt=runtime/org.gnome.Platform/x86_64/${GNOME_RUNTIME}; \
    flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo; \
    flatpak install --system -y --noninteractive --no-related flathub "$app"; \
    flatpak update --system -y --noninteractive --no-related --no-deps --commit="${PRUSASLICER_COMMIT}" "$app"; \
    flatpak update --system -y --noninteractive --no-related --no-deps --commit="${GNOME_RUNTIME_COMMIT}" "$rt"; \
    test "$(flatpak info --system --show-commit "$app")" = "${PRUSASLICER_COMMIT}"; \
    test "$(flatpak info --system --show-commit "$rt")" = "${GNOME_RUNTIME_COMMIT}"; \
    flatpak info --system "$app" | grep -qE "^ *Version: ${PRUSASLICER_VERSION}$"; \
    flatpak info --system "$app" | grep -qE "^ *Runtime: org.gnome.Platform/x86_64/${GNOME_RUNTIME}$"; \
    mkdir -p /out/runtime; \
    cp -a "$(flatpak info --system --show-location "$app")/files" /out/app; \
    cp -a "$(flatpak info --system --show-location "$rt")/files/lib" /out/runtime/lib; \
    test -d "$(flatpak info --system --show-location "$rt")/files/share/licenses"; \
    cp -a "$(flatpak info --system --show-location "$rt")/files/share/licenses" /out/runtime-licenses; \
    test -d /out/app/share/licenses


FROM base AS prusaslicer

# CPU-only: runs on max-01 with GPU_BATCH_PRINT_GUARD=off (no GPU visible).
# The binary runs on the runtime's own loader and libs, never Ubuntu's.
# rsvg-convert: slice-check.py turns its G-code plot (SVG) into the PNG preview.
USER root
RUN apt-get update --error-on=any -o Acquire::Retries=3 \
 && apt-get install -y --no-install-recommends librsvg2-bin \
 && rm -rf /var/lib/apt/lists/*
COPY --from=prusaslicer-fetch /out/app /opt/prusaslicer/app
COPY --from=prusaslicer-fetch /out/runtime /opt/prusaslicer/runtime
COPY --from=prusaslicer-fetch /out/runtime-licenses /licenses/gnome-runtime
RUN ln -s /opt/prusaslicer/app/share/licenses /licenses/prusaslicer
LABEL org.opencontainers.image.title="gpu-batch-prusaslicer" \
      org.opencontainers.image.description="PrusaSlicer (Flathub build) for headless slicing, under the gpu-batch runner. Licences: /licenses" \
      org.opencontainers.image.licenses="MIT AND AGPL-3.0-only"
RUN set -eux; \
    rtlib=/opt/prusaslicer/runtime/lib/x86_64-linux-gnu; \
    printf '#!/bin/sh\nexec %s/ld-linux-x86-64.so.2 --library-path /opt/prusaslicer/app/lib:%s /opt/prusaslicer/app/bin/prusa-slicer "$@"\n' "$rtlib" "$rtlib" \
      > /usr/local/bin/prusa-slicer; \
    chmod 755 /usr/local/bin/prusa-slicer

ARG PRUSASLICER_VERSION=2.9.8
ENV PRUSASLICER_VERSION=${PRUSASLICER_VERSION}

# Ship the stock apt sources: the snapshot pin is for the build only (homelab#1981).
# Left in, a runtime apt-get would read the CI runners' apt-cacher-ng (frozen at
# the build snapshot, and unresolvable outside the cluster). Last apt step above.
RUN mv /etc/apt/ubuntu.sources.orig /etc/apt/sources.list.d/ubuntu.sources \
 && rm -rf /var/lib/apt/lists/* \
 && grep -q '^URIs: http://archive.ubuntu.com/' /etc/apt/sources.list.d/ubuntu.sources \
 && ! grep -rsE 'apt-cacher-ng|snapshot\.ubuntu\.com' /etc/apt/sources.list /etc/apt/sources.list.d/

# Our files last: changing them never invalidates the downloads above.
COPY src/gpu_batch /opt/gpu-batch/gpu_batch
COPY LICENSE /licenses/gpu-batch-docker/LICENSE
COPY sources.json /licenses/sources.json
USER 1000:1000


# OrcaSlicer for the vt350 slice checks' estimates (gpu-batch-docker#13).
# Orca does publish Linux assets on GitHub (an Ubuntu 24.04 AppImage and a
# .flatpak bundle, both with digests), but the laptop prints from Flathub's
# com.orcaslicer.OrcaSlicer. Taking that same build means a cluster slice is
# byte-comparable with a laptop slice (AC5), and it runs on the very GNOME 50
# runtime commit the PrusaSlicer stage already pins. Same mechanics as
# prusaslicer-fetch: install with flatpak, pin both ostree commits, copy files.
FROM ubuntu-snapshot AS orcaslicer-fetch
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
ARG ORCASLICER_VERSION=2.5.4
ARG ORCASLICER_COMMIT=8028bffe8ad923113f06b99ecf15572f7214942eb0097b553d7608a9deaf0e73
ARG GNOME_RUNTIME=50
ARG GNOME_RUNTIME_COMMIT=c82961acd1b26075a73bb98ccffcbee2f6d7ce52bbd0888bdf616b0b073e06a0
RUN apt-get update --error-on=any -o Acquire::Retries=3 \
 && apt-get install -y --no-install-recommends flatpak ca-certificates \
 && rm -rf /var/lib/apt/lists/*
RUN set -eux; \
    app=app/com.orcaslicer.OrcaSlicer/x86_64/stable; \
    rt=runtime/org.gnome.Platform/x86_64/${GNOME_RUNTIME}; \
    flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo; \
    flatpak install --system -y --noninteractive --no-related flathub "$app"; \
    flatpak update --system -y --noninteractive --no-related --no-deps --commit="${ORCASLICER_COMMIT}" "$app"; \
    flatpak update --system -y --noninteractive --no-related --no-deps --commit="${GNOME_RUNTIME_COMMIT}" "$rt"; \
    test "$(flatpak info --system --show-commit "$app")" = "${ORCASLICER_COMMIT}"; \
    test "$(flatpak info --system --show-commit "$rt")" = "${GNOME_RUNTIME_COMMIT}"; \
    flatpak info --system "$app" | grep -qE "^ *Version: ${ORCASLICER_VERSION}$"; \
    flatpak info --system "$app" | grep -qE "^ *Runtime: org.gnome.Platform/x86_64/${GNOME_RUNTIME}$"; \
    mkdir -p /out/runtime; \
    cp -a "$(flatpak info --system --show-location "$app")/files" /out/app; \
    cp -a "$(flatpak info --system --show-location "$rt")/files/lib" /out/runtime/lib; \
    test -d "$(flatpak info --system --show-location "$rt")/files/share/licenses"; \
    cp -a "$(flatpak info --system --show-location "$rt")/files/share/licenses" /out/runtime-licenses; \
    test -d /out/app/share/licenses


FROM base AS orcaslicer

# CPU-only: runs on max-01 with GPU_BATCH_PRINT_GUARD=off (no GPU visible).
# Flathub's Orca is an FHS build: its resources path is compiled in as
# /app/share/OrcaSlicer, so the app goes to /app, as inside the sandbox.
# The binary runs on the runtime's own loader and libs, never Ubuntu's.
# LC_NUMERIC=C is what the flatpak's entrypoint sets (BambuStudio#3440).
#
# Headless use (AC3, read from v2.5.0's src/OrcaSlicer.cpp): user presets
# with `inherits` resolve only against <datadir>/system, which the GUI fills
# by copying resources/profiles/<Vendor>.opc there on first run and the CLI
# never does; and a user preset must sit in <datadir>/user/default/<type>/
# (matched by file identity). `orca-datadir <dir> <Vendor>...` lays out the
# system half. rsvg-convert: slice-check.py's G-code plot.
USER root
RUN apt-get update --error-on=any -o Acquire::Retries=3 \
 && apt-get install -y --no-install-recommends librsvg2-bin \
 && rm -rf /var/lib/apt/lists/*
COPY --from=orcaslicer-fetch /out/app /app
COPY --from=orcaslicer-fetch /out/runtime /opt/orcaslicer/runtime
COPY --from=orcaslicer-fetch /out/runtime-licenses /licenses/gnome-runtime
RUN ln -s /app/share/licenses /licenses/orcaslicer
LABEL org.opencontainers.image.title="gpu-batch-orcaslicer" \
      org.opencontainers.image.description="OrcaSlicer (Flathub build) for headless slicing, under the gpu-batch runner. Licences: /licenses" \
      org.opencontainers.image.licenses="MIT AND AGPL-3.0-only"
RUN set -eux; \
    rtlib=/opt/orcaslicer/runtime/lib/x86_64-linux-gnu; \
    printf '#!/bin/sh\nexport LC_NUMERIC=C\nexec %s/ld-linux-x86-64.so.2 --library-path /app/lib:%s /app/bin/orca-slicer "$@"\n' "$rtlib" "$rtlib" \
      > /usr/local/bin/orca-slicer; \
    printf '#!/bin/sh\n# orca-datadir DIR VENDOR...: install vendors system profiles into DIR/system, as the GUI does on first run\nset -eu\nd=$1; shift\nmkdir -p "$d/system" "$d/user/default/machine" "$d/user/default/process" "$d/user/default/filament"\nfor v in "$@"; do cp /app/share/OrcaSlicer/profiles/"$v".opc "$d/system/"; done\n' \
      > /usr/local/bin/orca-datadir; \
    chmod 755 /usr/local/bin/orca-slicer /usr/local/bin/orca-datadir

ARG ORCASLICER_VERSION=2.5.4
ENV ORCASLICER_VERSION=${ORCASLICER_VERSION}

# Ship the stock apt sources: the snapshot pin is for the build only (homelab#1981).
# Left in, a runtime apt-get would read the CI runners' apt-cacher-ng (frozen at
# the build snapshot, and unresolvable outside the cluster). Last apt step above.
RUN mv /etc/apt/ubuntu.sources.orig /etc/apt/sources.list.d/ubuntu.sources \
 && rm -rf /var/lib/apt/lists/* \
 && grep -q '^URIs: http://archive.ubuntu.com/' /etc/apt/sources.list.d/ubuntu.sources \
 && ! grep -rsE 'apt-cacher-ng|snapshot\.ubuntu\.com' /etc/apt/sources.list /etc/apt/sources.list.d/

# Our files last: changing them never invalidates the downloads above.
COPY src/gpu_batch /opt/gpu-batch/gpu_batch
COPY LICENSE /licenses/gpu-batch-docker/LICENSE
COPY sources.json /licenses/sources.json
USER 1000:1000
