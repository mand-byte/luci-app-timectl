#!/bin/sh
# Packs this source tree into an OpenWrt .apk without the SDK, the same way
# include/package-pack.mk of OpenWrt 25.12 does it. The package holds only
# scripts and text files, so nothing is compiled.
#
# Needs apk-tools 3 (the "apk" program, as used by OpenWrt 25.12) on the build
# machine and must run as root (or under fakeroot) so the files are owned by root.
#
# usage: sh build-apk.sh [output-directory]        (APK=/path/to/apk to pick the binary)

set -e

NAME=luci-app-timectl
VERSION=1.1.0-r1
DEPENDS="libc luci-base firewall4 dnsmasq-full conntrack ucode-mod-uloop"
APK=${APK:-apk}

HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:-$HERE/dist}
W=$(mktemp -d)

trap 'rm -rf "$W"' EXIT

mkdir -p "$W/root/www" "$W/root/lib/apk/packages" "$OUT"
cp -R "$HERE/root/." "$W/root/"
cp -R "$HERE/htdocs/." "$W/root/www/"

find "$W/root" -type d -exec chmod 755 {} +
find "$W/root" -type f -exec chmod 644 {} +
chmod 755 "$W/root/etc/init.d/timectl" "$W/root/etc/hotplug.d/ntp/30-timectl"
chmod 600 "$W/root/etc/config/timectl"

# file list and config files, where OpenWrt's install scripts look for them
(cd "$W/root" && find . \( -type f -o -type l \) | sed 's|^\.||' | grep -v '^/lib/apk/packages/' | sort) \
	> "$W/root/lib/apk/packages/$NAME.list"
echo "/etc/config/timectl" > "$W/root/lib/apk/packages/$NAME.conffiles"
echo "/etc/config/timectl $(sha256sum "$W/root/etc/config/timectl" | cut -d' ' -f1)" \
	> "$W/root/lib/apk/packages/$NAME.conffiles_static"

cat > "$W/post-install" <<EOF
#!/bin/sh
[ "\${IPKG_NO_SCRIPT}" = "1" ] && exit 0
[ -s \${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. \${IPKG_INSTROOT}/lib/functions.sh
export root="\${IPKG_INSTROOT}"
export pkgname="$NAME"
add_group_and_user
default_postinst
[ -n "\${IPKG_INSTROOT}" ] || {
	rm -f /tmp/luci-indexcache.*
	rm -rf /tmp/luci-modulecache/
	/etc/init.d/rpcd reload 2>/dev/null
	[ "\${PKG_UPGRADE}" != "1" ] || /etc/init.d/timectl restart 2>/dev/null
	exit 0
}
EOF

{
	echo '#!/bin/sh'
	echo 'export PKG_UPGRADE=1'
	sed '/^#!/d' "$W/post-install"
} > "$W/post-upgrade"

cat > "$W/pre-deinstall" <<EOF
#!/bin/sh
[ -s \${IPKG_INSTROOT}/lib/functions.sh ] || exit 0
. \${IPKG_INSTROOT}/lib/functions.sh
export root="\${IPKG_INSTROOT}"
export pkgname="$NAME"
default_prerm
EOF

"$APK" mkpkg \
	--info "name:$NAME" \
	--info "version:$VERSION" \
	--info "description:Per-device internet time control for OpenWrt: time slots, daily allowance, domain whitelist and blacklist" \
	--info "arch:noarch" \
	--info "license:Apache-2.0" \
	--info "origin:$NAME" \
	--info "depends:$DEPENDS" \
	--script "post-install:$W/post-install" \
	--script "post-upgrade:$W/post-upgrade" \
	--script "pre-deinstall:$W/pre-deinstall" \
	--files "$W/root" \
	--output "$OUT/$NAME-$VERSION.apk"

echo "built $OUT/$NAME-$VERSION.apk"
