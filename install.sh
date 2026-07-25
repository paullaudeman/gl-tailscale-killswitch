#!/bin/sh
#
# Runs ON the router.
#
# Deliberately avoids install(1): it is absent from OpenWrt's busybox, and
# with `set -e` the whole installer dies on the first use. cp + chmod only.
#
set -e

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "installing gl-ts-killswitch"

cp "$SRC_DIR/src/gl-ts-killswitch"        /usr/sbin/gl-ts-killswitch
chmod 0755                                 /usr/sbin/gl-ts-killswitch

cp "$SRC_DIR/etc/init.d/gl-ts-killswitch" /etc/init.d/gl-ts-killswitch
chmod 0755                                 /etc/init.d/gl-ts-killswitch

mkdir -p /etc/hotplug.d/iface
cp "$SRC_DIR/etc/hotplug.d/iface/99-gl-ts-killswitch" /etc/hotplug.d/iface/99-gl-ts-killswitch
chmod 0644                                             /etc/hotplug.d/iface/99-gl-ts-killswitch

# Survive sysupgrade. The rc.d symlink is listed explicitly: without it the
# service is preserved but not enabled, so after a firmware update the config
# trigger is dead and only the hotplug hook still fires.
mkdir -p /lib/upgrade/keep.d
cat > /lib/upgrade/keep.d/gl-ts-killswitch <<'EOF'
/usr/sbin/gl-ts-killswitch
/etc/init.d/gl-ts-killswitch
/etc/hotplug.d/iface/99-gl-ts-killswitch
/etc/rc.d/S99gl-ts-killswitch
/etc/gl-ts-killswitch.intent
/etc/gl-ts-killswitch.override
EOF

/etc/init.d/gl-ts-killswitch enable
/etc/init.d/gl-ts-killswitch start

echo
echo "installed."
echo
gl-ts-killswitch status
