FROM debian:trixie
SHELL ["/bin/bash","-euo","pipefail","-c"]
RUN apt-get update -qq && apt-get install -y -qq ca-certificates curl gnupg >/dev/null && curl -fsSL https://archive.raspberrypi.com/debian/raspberrypi.gpg.key | gpg --dearmor -o /usr/share/keyrings/rpi.gpg && echo 'deb [signed-by=/usr/share/keyrings/rpi.gpg] http://archive.raspberrypi.com/debian trixie main' > /etc/apt/sources.list.d/rpi.list
# The archive's key signs itself with SHA-1, which Debian stopped taking in February 2026.
RUN mkdir -p /etc/crypto-policies/back-ends && sed -E 's/^(sha1\.second_preimage_resistance *= *).*/\12028-01-01/' /usr/share/apt/default-sequoia.config > /etc/crypto-policies/back-ends/apt-sequoia.config
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq rpd-x-core rpd-theme rpd-wallpaper-trixie lxterminal geany thonny chromium dbus-x11 xdotool wmctrl fonts-jetbrains-mono x11-utils > /tmp/log || { tail -20 /tmp/log; exit 1; }
RUN useradd -m -s /bin/bash pi
