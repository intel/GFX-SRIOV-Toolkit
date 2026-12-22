# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Intel Corporation
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
ARG USE_APT_PROXY=false
ARG EDGE_PPA_URL="https://download.01.org/edge-linux-overlay/ubuntu/"
ARG EDGE_PPA_SIGNER_FILE="9C63745D2A211728B8CE98C5F84B1B6A704E41B2.gpg"
ARG INSTALL_PROFILE="default"
# x11 (default) or wayland; selects which host-render entrypoint ships in the image.
ARG DISPLAY_SERVER="x11"
ARG HTTP_PROXY=""
ARG HTTPS_PROXY=""
ARG NO_PROXY="localhost,127.0.0.1"
ENV http_proxy=${HTTP_PROXY}
ENV https_proxy=${HTTPS_PROXY}
ENV HTTP_PROXY=${HTTP_PROXY}
ENV HTTPS_PROXY=${HTTPS_PROXY}
ENV no_proxy=${NO_PROXY}
ENV NO_PROXY=${NO_PROXY}
ENV XDG_RUNTIME_DIR=/tmp/xdg-runtime
ENV NO_AT_BRIDGE=1

RUN if [ "$USE_APT_PROXY" = "true" ] && [ -n "$HTTP_PROXY" ]; then \
      proxy_http="$HTTP_PROXY"; \
      proxy_https="${HTTPS_PROXY:-$HTTP_PROXY}"; \
      printf '%s\n' \
        "Acquire::ftp::Proxy \"$proxy_http\";" \
        "Acquire::http::Proxy \"$proxy_http\";" \
        "Acquire::https::Proxy \"$proxy_https\";" \
        > /etc/apt/apt.conf.d/99proxy.conf; \
      for h in $(echo "$NO_PROXY" | tr ',' ' '); do \
        case "$h" in .*) h="*$h" ;; esac; \
        printf 'Acquire::http::proxy::%s "DIRECT";\nAcquire::https::proxy::%s "DIRECT";\n' "$h" "$h"; \
      done >> /etc/apt/apt.conf.d/99proxy.conf; \
    fi \
    && apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    vim \
    curl \
    wget \
    gnupg \
    lsb-release \
    bash \
    dbus \
    net-tools \
    openbox \
    libgl1-mesa-dri \
    mesa-utils \
    openssh-client \
    glmark2 \
    glmark2-wayland \
    lsof \
    && if [ "$DISPLAY_SERVER" = "wayland" ]; then \
      apt-get install -y --no-install-recommends \
        libwayland-bin libwayland-client0 libwayland-cursor0 libwayland-egl1 libwayland-server0 \
        libxkbcommon0; \
    fi \
    && rm -rf /var/lib/apt/lists/*

RUN set -eux; \
    EDGE_GPG_KEY_PATH="/etc/apt/trusted.gpg.d/edge.gpg"; \
    EDGE_SOURCES_FILE="/etc/apt/sources.list.d/edge-ppa.list"; \
    EDGE_PREFS_FILE="/etc/apt/preferences.d/90-intel-graphics-edge"; \
    EDGE_PIN_ORIGIN="download.01.org"; \
    if wget -q "${EDGE_PPA_URL}${EDGE_PPA_SIGNER_FILE}" -O "$EDGE_GPG_KEY_PATH"; then \
      :; \
    elif wget -q "${EDGE_PPA_URL}intel-graphics.gpg" -O "$EDGE_GPG_KEY_PATH"; then \
      :; \
    elif wget -q "${EDGE_PPA_URL}edge.gpg" -O "$EDGE_GPG_KEY_PATH"; then \
      :; \
    else \
      echo "Failed to fetch Edge GPG key from $EDGE_PPA_URL"; \
      exit 1; \
    fi; \
    printf '%s\n' \
      "deb ${EDGE_PPA_URL} noble multimedia main non-free kernels" \
      "deb-src ${EDGE_PPA_URL} noble multimedia main non-free kernels" \
      > "$EDGE_SOURCES_FILE"; \
    printf '%s\n' \
      "Package: *" \
      "Pin: origin ${EDGE_PIN_ORIGIN}" \
      "Pin-Priority: 900" \
      > "$EDGE_PREFS_FILE"; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --allow-downgrades \
      libdrm-dev libdrm2 \
      libigdgmm12 libigdgmm-dev \
      libva-dev libva-drm2 libva-glx2 libva-x11-2 libva2 va-driver-all \
      vainfo \
      intel-media-va-driver-non-free \
      libvpl-dev libvpl2 onevpl-tools libvpl-tools \
      libmfx-gen-dev libmfx-gen1.2 \
      libegl-mesa0 libegl1-mesa-dev libgbm-dev libgbm1 libgl1-mesa-dev libgl1-mesa-dri libgles2-mesa-dev mesa-common-dev libglx-mesa0 mesa-drm-shim mesa-libgallium mesa-opencl-icd mesa-vulkan-drivers; \
    if [ "$INSTALL_PROFILE" = "full" ]; then \
      DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --allow-downgrades \
        libva-wayland2 \
        libwayland-bin libwayland-client0 libwayland-cursor0 libwayland-dev libwayland-server0 \
        weston \
        gir1.2-gstreamer-1.0 gstreamer1.0-tools libgstreamer1.0-0 libgstreamer1.0-dev \
        gir1.2-gst-plugins-base-1.0 gstreamer1.0-alsa gstreamer1.0-gl gstreamer1.0-plugins-base-apps gstreamer1.0-plugins-base gstreamer1.0-x libgstreamer-gl1.0-0 libgstreamer-plugins-base1.0-0 libgstreamer-plugins-base1.0-dev \
        gir1.2-gst-plugins-bad-1.0 gstreamer1.0-opencv gstreamer1.0-plugins-bad-apps gstreamer1.0-plugins-bad libgstreamer-opencv1.0-0 libgstreamer-plugins-bad1.0-0 libgstreamer-plugins-bad1.0-dev \
        gstreamer1.0-gtk3 gstreamer1.0-plugins-good gstreamer1.0-pulseaudio gstreamer1.0-qt5 gstreamer1.0-qt6 \
        gstreamer1.0-plugins-ugly \
        gir1.2-gst-rtsp-server-1.0 gstreamer1.0-rtsp libgstrtspserver-1.0-0 libgstrtspserver-1.0-dev \
        ffmpeg libavcodec-dev libavcodec-extra62 libavcodec-extra \
        libavdevice-dev libavdevice62 \
        libavfilter-dev libavfilter-extra11 libavfilter-extra \
        libavformat-dev libavformat-extra62 libavformat-extra \
        libavutil-dev libavutil60 \
        libswresample-dev libswresample6 \
        libswscale-dev libswscale9 \
        linux-firmware; \
    fi; \
    rm -rf /var/lib/apt/lists/*

  COPY host-container/start-host-x11.sh /usr/local/bin/start-host-x11.sh
  COPY host-container/start-host-wayland.sh /usr/local/bin/start-host-wayland.sh
  RUN chmod +x /usr/local/bin/start-host-x11.sh /usr/local/bin/start-host-wayland.sh \
      && ln -sf "/usr/local/bin/start-host-${DISPLAY_SERVER}.sh" /usr/local/bin/start-host.sh

  # Generated at build time because the non-root entrypoint cannot write /etc.
  RUN dbus-uuidgen --ensure=/etc/machine-id

  # launch-docker.sh overrides this with the host user's uid:gid.
  USER ubuntu

  CMD ["/usr/local/bin/start-host.sh"]
