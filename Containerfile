#
# Base
#

FROM quay.io/almalinuxorg/almalinux-bootc:10.3@sha256:1006130a05d9cee08e07d25bebeacdd708d1f94281f09f7a1211436fe520cfcf AS base
ARG TARGETARCH
ARG TARGETVARIANT

# Lifted from AlmaLinux atomic-desktop

RUN --mount=type=cache,id=dnf-alma10-$TARGETARCH$TARGETVARIANT,target=/var/cache/dnf,sharing=locked <<EORUN
set -euxo pipefail

dnf --setopt=keepcache=True install -y 'dnf-command(config-manager)' epel-release
dnf config-manager --set-enabled crb

# EPEL ships it's own epel-release package, let's make sure we've got that one
# We've got to do it this way because the package is named differently in x86_64_v2
dnf --setopt=keepcache=True upgrade -y $(dnf repoquery --installed --qf '%{name}' --whatprovides epel-release)

# RPM cache is a build-only mount; only dnf state stays in the layer.
rm -rf /var/lib/dnf
EORUN

# Install common packages

RUN --mount=type=cache,id=dnf-alma10-$TARGETARCH$TARGETVARIANT,target=/var/cache/dnf,sharing=locked <<EORUN
set -euxo pipefail

dnf --setopt=keepcache=True install -y \
    distrobox \
    firewalld \
    git-core \
    tmux \
    rsync \
    vdo \
    wireguard-tools \
    ;

rm -rf /var/lib/dnf /var/cache/ldconfig /var/log/*
EORUN

# Fingerprint authentication is not used, and fprintd-pam is not installed.
RUN authselect disable-feature with-fingerprint

# Fix logging in with userdb users. The sed is written with an extra
# capture because I couldn't get \& into the s///.

RUN sed -E -i -e 's/^((shadow|gshadow):\s+files)$/\1 systemd/' \
    /usr/share/authselect/*/*/nsswitch.conf \
    /etc/authselect/nsswitch.conf
COPY userdb/etc /etc

# Install Linode DNS updater

COPY linode-dns-updater/usr /usr
RUN systemctl enable update-linode-dns.timer

# DNS is managed by NetworkManager via systemd-resolved; without this the
# resolver D-Bus activation fails at boot because the unit is not aliased.
RUN systemctl enable systemd-resolved.service

# Allow auto-updates

RUN systemctl enable bootc-fetch-apply-updates.timer
RUN systemctl enable podman-auto-update.timer

# Relocate SELinux policy modules into /etc so they survive on an
# immutable /usr (lifted from AlmaLinux atomic-desktop).

RUN <<EORUN
set -euxo pipefail

mv /var/lib/selinux/targeted/active/modules/* /etc/selinux/targeted/modules/
find /var/lib/selinux -empty -delete
EORUN

RUN bootc container lint --fatal-warnings --no-truncate


#
# Headless
#

FROM base AS headless-no-clevis
ARG TARGETARCH
ARG TARGETVARIANT

RUN systemctl set-default multi-user.target

# Enable console blanking.

COPY <<EOF /usr/lib/bootc/kargs.d/50-consoleblank.toml
kargs = ["consoleblank=300"]
EOF

# Set up server-style networking

RUN --mount=type=cache,id=dnf-alma10-$TARGETARCH$TARGETVARIANT,target=/var/cache/dnf,sharing=locked <<EORUN
set -euxo pipefail

dnf --setopt=keepcache=True install -y NetworkManager-config-server

# No NFS root or client mounts on headless hosts.
dnf remove -y nfs-utils gssproxy

rm -rf /var/lib/dnf
EORUN

# Headless by default: no Bluetooth. Hosts that need it can re-enable it.
RUN systemctl disable bluetooth.service

# Define common users

COPY headless-users/etc /etc

# Install Apache with mod_md (for Let's Encrypt)

RUN --mount=type=cache,id=dnf-alma10-$TARGETARCH$TARGETVARIANT,target=/var/cache/dnf,sharing=locked <<EORUN
set -euxo pipefail

dnf --setopt=keepcache=True install -y httpd mod_md
rm -r /run/httpd
systemctl enable httpd.service
setsebool -P httpd_can_network_connect on
mv /var/www /usr/share/www
sed -i -e 's,/var/www,/usr/share/www,' /etc/httpd/conf/httpd.conf

rm -rf /var/lib/dnf /var/cache/ldconfig
EORUN
COPY httpd/usr/ /usr/
COPY httpd/etc/ /etc/
RUN <<EORUN
set -euxo pipefail

firewall-offline-cmd --add-service http --add-service https
find /etc/firewalld -name '*.old' -delete
rm -rf /var/log/*
EORUN

# Install Rex. The packaged services stay disabled until a server mode is chosen.
COPY rex/etc/ /etc/
COPY rex/usr/ /usr/
RUN --mount=type=cache,id=dnf-alma10-$TARGETARCH$TARGETVARIANT,target=/var/cache/dnf,sharing=locked <<EORUN
set -euxo pipefail

systemd-sysusers /usr/lib/sysusers.d/rex.conf
rpm --import https://pkgs.superlogical.com/rex/keys/rex.asc
dnf --setopt=keepcache=True install -y rex

rm -rf /var/lib/dnf /var/cache/ldconfig /var/log/dnf.librepo.log /var/log/dnf.log /var/log/dnf.rpm.log /var/log/hawkey.log
EORUN

RUN bootc container lint --fatal-warnings


FROM headless-no-clevis AS headless
ARG TARGETARCH
ARG TARGETVARIANT

# Install and enable Clevis

RUN --mount=type=cache,id=dnf-alma10-$TARGETARCH$TARGETVARIANT,target=/var/cache/dnf,sharing=locked <<EORUN
set -euxo pipefail

dnf --setopt=keepcache=True install -y clevis-dracut clevis-luks clevis-systemd

mkdir -p /usr/lib/bootc/kargs.d
echo 'kargs = ["rd.neednet=1"]' >> /usr/lib/bootc/kargs.d/99-clevis-pin-tang.toml
kver=$(cd /usr/lib/modules && echo *)
dracut -vf /usr/lib/modules/$kver/initramfs.img $kver

# dracut-initramfs-restore does not know bootc's canonical initramfs path.
ln -s initramfs.img /usr/lib/modules/$kver/initrd

rm -rf /var/lib/dnf /var/cache/ldconfig /var/log/*
EORUN
COPY clevis/etc /etc

RUN bootc container lint --fatal-warnings


#
# aspen
#

FROM headless AS aspen

COPY <<EOF /etc/hostname
aspen.wthrd.com
EOF

COPY --chmod=600 network/aspen-*.nmconnection /etc/NetworkManager/system-connections/

RUN --mount=source=/httpd,target=/httpd /httpd/configure-for-host aspen.wthrd.com

RUN --mount=source=/httpd,target=/httpd /httpd/check-config
RUN bootc container lint --fatal-warnings


#
# dogwood
#

FROM headless AS dogwood

COPY <<EOF /etc/hostname
dogwood.wthrd.com
EOF

COPY --chmod=600 network/dogwood-*.nmconnection /etc/NetworkManager/system-connections/

RUN --mount=source=/httpd,target=/httpd /httpd/configure-for-host dogwood.wthrd.com

RUN --mount=source=/httpd,target=/httpd /httpd/check-config
RUN bootc container lint --fatal-warnings


#
# elm
#

FROM headless AS elm

COPY <<EOF /etc/hostname
elm.wthrd.com
EOF

COPY --chmod=600 network/elm-*.nmconnection /etc/NetworkManager/system-connections/

RUN --mount=source=/httpd,target=/httpd,ro /httpd/configure-for-host elm.wthrd.com

COPY kanidm/etc/ /etc/
COPY kanidm/usr/ /usr/
COPY ntfy/etc/ /etc/
COPY ntfy/usr/ /usr/

RUN --mount=source=/httpd,target=/httpd /httpd/check-config
RUN bootc container lint --fatal-warnings


#
# plum
#

FROM headless AS plum

COPY <<EOF /etc/hostname
plum.wthrd.com
EOF

COPY --chmod=600 network/plum-*.nmconnection /etc/NetworkManager/system-connections/

RUN --mount=source=/httpd,target=/httpd /httpd/configure-for-host plum.wthrd.com

RUN --mount=source=/httpd,target=/httpd /httpd/check-config
RUN bootc container lint --fatal-warnings


#
# tan
#

FROM headless AS tan

COPY <<EOF /etc/hostname
tan.wthrd.com
EOF

RUN --mount=source=/httpd,target=/httpd /httpd/configure-for-host tan.wthrd.com

RUN --mount=source=/httpd,target=/httpd /httpd/check-config
RUN bootc container lint --fatal-warnings


#
# hickory
#

FROM headless AS hickory
ARG TARGETARCH
ARG TARGETVARIANT

COPY <<EOF /etc/hostname
hickory.wthrd.com
EOF

# At least the Realtek ethernet gets trashed by suspend when the
# kernel sets up ASPM; leave ASPM configured however the firmware set
# it up.

COPY <<EOF /usr/lib/bootc/kargs.d/50-fix-ethernet-resume.toml
kargs = ["pcie_aspm=off"]
EOF

# Disable suspend on lid close when plugged in.

COPY <<EOF /etc/systemd/logind.conf.d/lid-close.conf
[Login]
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
EOF

# Install hardware support.

RUN --mount=type=cache,id=dnf-alma10-$TARGETARCH$TARGETVARIANT,target=/var/cache/dnf,sharing=locked <<EORUN
set -euxo pipefail

dnf --setopt=keepcache=True install -y iwlwifi-mvm-firmware wireless-regdb alsa-sof-firmware
rm -rf /var/lib/dnf /var/cache/ldconfig /var/log/*
EORUN

# Laptop hardware: keep Bluetooth enabled (disabled by default in headless).
# Match the directory mode expected by bluetooth.service.
RUN systemctl enable bluetooth.service && chmod 0555 /etc/bluetooth

# NVMe completion-queue interrupts are managed by the kernel. Excluding them
# avoids a pair of warnings for every queue each time irqbalance starts.
RUN echo 'IRQBALANCE_ARGS="--banmod=nvme"' >> /etc/sysconfig/irqbalance

COPY --chmod=600 network/hickory-eno1.nmconnection /etc/NetworkManager/system-connections/

RUN --mount=source=/httpd,target=/httpd /httpd/configure-for-host hickory.wthrd.com

RUN --mount=source=/httpd,target=/httpd /httpd/check-config
RUN bootc container lint --fatal-warnings
