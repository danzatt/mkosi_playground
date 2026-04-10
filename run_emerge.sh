#!/bin/bash
# Sandbox script for running emerge to install Flatcar binary packages
# into /build using portage installed via pipx.

set -euo pipefail
set -x

ARCH="amd64-usr"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$SCRIPT_DIR/build"
BINHOST_URL="https://bincache.flatcar-linux.net/boards/amd64-usr/4643.0.0+nightly-20260318-2100/pkgs/"
REPOS="$SCRIPT_DIR/repos/scripts/sdk_container/src/third_party"
ETC="$SCRIPT_DIR/etc"
VAR="$SCRIPT_DIR/var"

clone_repos() {
    local REPOS_DIR="$SCRIPT_DIR/repos"
    if [[ -d "$REPOS_DIR/scripts/sdk_container/src/third_party/coreos-overlay" ]]; then
        echo "==> Repos already cloned, skipping"
        return
    fi

    echo "==> Cloning flatcar/scripts (sparse checkout)..."
    mkdir -p "$REPOS_DIR"
    git clone --filter=blob:none --sparse --branch "main-4643.0.0-nightly-20260318-2100" \
        https://github.com/flatcar/scripts.git "$REPOS_DIR/scripts"

    (
        cd "$REPOS_DIR/scripts"
        git sparse-checkout set \
            sdk_container/src/third_party/coreos-overlay \
            sdk_container/src/third_party/portage-stable
    )
    echo "==> Repos cloned"
}
clone_repos

rm -rf "$BUILD_DIR"
rm -rf "$ETC" "$VAR"
mkdir -p "$ETC" "$VAR" "$BUILD_DIR"

cp "$SCRIPT_DIR/commands" "$VAR"

# Setup /build

mkdir -p build/$ARCH/etc/portage/ build/$ARCH/etc/portage/repos.conf build/$ARCH/etc/

ln -sf /var/db/repos/coreos-overlay/coreos/user-patches/ build/$ARCH/etc/portage/patches
ln -sf /var/db/repos/coreos-overlay/profiles/coreos/amd64/generic build/$ARCH/etc/portage/make.profile

cat >> build/$ARCH/etc/portage/package.accept_keywords << 'EOF'
dev-libs/glib ~amd64
app-crypt/p11-kit ~amd64
net-libs/gnutls ~amd64
EOF

cat > build/$ARCH/etc/portage/repos.conf/coreos-overlay.conf << 'EOF'
[coreos-overlay]
location = /var/db/repos/coreos-overlay
EOF
cat > build/$ARCH/etc/portage/repos.conf/portage-stable.conf << 'EOF'
[DEFAULT]
main-repo = portage-stable

[portage-stable]
location = /var/db/repos/portage-stable

# Override the default gentoo repo from make.globals repos.conf
[gentoo]
disabled = true
EOF

# Create /etc/passwd and /etc/group with portage user/group for the sandbox.
# Without these, portage emits repeated "portage user or group missing" warnings
# and chgrp fails. The -userpriv -userfetch -usersync FEATURES prevent portage
# from actually calling setgid(250) (which would fail since gid 250 isn't mapped
# in the user namespace).
cat > "build/$ARCH/etc/passwd" << 'EOF'
root:x:0:0:root:/root:/bin/bash
portage:x:250:250:portage:/var/tmp/portage:/bin/false
nobody:x:65534:65534:nobody:/:/bin/false
sdk:x:1002:1003::/home/sdk:/bin/bash
EOF

cat > "build/$ARCH/etc/group" << 'EOF'
root:x:0:
portage::250:portage,sdk
nobody:x:65534:
EOF

cat > "build/$ARCH/etc/shadow" << 'EOF'
root:*:1::::::
portage:*:1::::::
nobody:*:1::::::
EOF
chmod 600 "build/$ARCH/etc/shadow"

cat > "build/$ARCH/etc/portage/make.conf" << 'EOF'
DISTDIR="/mnt/host/source/.cache/distfiles"
EMERGE_DEFAULT_OPTS="--oneshot --verbose"
PORTAGE_USERNAME="sdk"

PKGDIR="/build/amd64-usr/var/lib/portage/pkgs"
PORTAGE_BINHOST=" https://bincache.flatcar-linux.net/boards/amd64-usr/4643.0.0+nightly-20260318-2100/pkgs/"
PORT_LOGDIR="/build/amd64-usr/var/log/portage"

ROOT="/build/amd64-usr/"
PORTAGE_TMPDIR="/build/amd64-usr/var/tmp"

CBUILD="x86_64-pc-linux-gnu"
CHOST="x86_64-cros-linux-gnu"
HOSTCC="x86_64-pc-linux-gnu-gcc"

GENERATE_SLSA_PROVENANCE="true"
MAKEOPTS="--jobs=32 --load-average=64"
EOF

# Setup /etc

mkdir -p "$ETC/portage" "$ETC/portage/profile/"

ln -sf /build/$ARCH/etc/group "$ETC/group"
ln -sf /build/$ARCH/etc/passwd "$ETC/passwd"
ln -sf /build/$ARCH/etc/shadow "$ETC/shadow"
ln -sf /var/db/repos/coreos-overlay/profiles/coreos/amd64/sdk "$ETC/portage/make.profile"

cat > "$ETC/portage/make.conf" << 'EOF'
DISTDIR="/mnt/host/source/.cache/distfiles"
EMERGE_DEFAULT_OPTS="--oneshot --verbose"
PORTAGE_USERNAME="sdk"

PKGDIR="/var/lib/portage/pkgs"
PORTAGE_BINHOST=" "
PORT_LOGDIR="/var/log/portage"
EOF

# Auto-generate package.provided for IDEPEND packages.
# When ROOT != /, portage resolves IDEPEND against the host (/), but our
# sandbox has an empty host vardb. This tells portage those packages are
# already installed, avoiding IDEPEND resolution failures.
"$SCRIPT_DIR/gen_package_provided.sh" "$BINHOST_URL" "$ETC/portage/profile/package.provided"

# Setup /var
mkdir -p "$VAR/db/repos/"
cp -r "$REPOS/portage-stable" "$VAR/db/repos/"
cp -r "$REPOS/coreos-overlay" "$VAR/db/repos/"

# override FETCHCOMMAND
cat >> build/$ARCH/etc/portage/make.conf << 'EOF'
FETCHCOMMAND="curl -Lo \"\${DISTDIR}/\${FILE}\" \"\${URI}\""
RESUMECOMMAND="curl -Lo \"\${DISTDIR}/\${FILE}\" \"\${URI}\""
FEATURES="-sandbox -usersandbox -pid-sandbox -network-sandbox -ipc-sandbox -cgroup binpkg-multi-instance -strict -preserve-libs -userpriv -userfetch -usersync"
EOF

cat >> etc/portage/make.conf << 'EOF'
FETCHCOMMAND="curl -Lo \"\${DISTDIR}/\${FILE}\" \"\${URI}\""
RESUMECOMMAND="curl -Lo \"\${DISTDIR}/\${FILE}\" \"\${URI}\""
FEATURES="-sandbox -usersandbox -pid-sandbox -network-sandbox -ipc-sandbox -cgroup binpkg-multi-instance -strict -preserve-libs -userpriv -userfetch -usersync"
EOF

#    --dir /usr \
#    --overlay-lowerdir /usr \
#    --overlay-upperdir "$SCRIPT_DIR/usr" \
#    --overlay-workdir "$SCRIPT_DIR/usr-work" \
#    --overlay /usr \
#    --dev /build/$ARCH/dev \
#    --proc /build/$ARCH/proc \
#    --tmpfs /build/$ARCH/tmp \
#    --tmpfs /build/$ARCH/run \
mkosi-sandbox \
    --become-root \
    --suppress-chown \
    \
    --dev /dev \
    --proc /proc \
    --tmpfs /tmp \
    --tmpfs /run \
    --ro-bind /opt /opt \
    \
    --ro-bind /usr /usr \
    \
    --bind "$ETC" /etc \
    --bind "$VAR" /var \
    --tmpfs "$HOME" \
    \
    --symlink usr/bin /bin \
    --symlink usr/lib /lib \
    --symlink usr/lib64 /lib64 \
    --symlink usr/sbin /sbin \
    \
    --bind "$BUILD_DIR" /build \
    \
    --setenv PATH /usr/bin:/usr/sbin:/usr/local/sbin \
    --setenv PORTAGE_OVERRIDE_EPREFIX "" \
    --setenv ROOT /build/$ARCH \
    --setenv PORTAGE_CONFIGROOT /build/$ARCH \
    \
    --ro-bind /etc/resolv.conf /etc/resolv.conf \
    --ro-bind /etc/ssl /etc/ssl \
    --ro-bind /etc/pki /etc/pki \
    --ro-bind /opt/pipx/venvs/portage/share/ /share \
    \
    bash -C /var/commands
