# Package Makefile for building inside the OpenWrt SDK / buildroot.
# The directory has to be named luci-app-timectl (luci.mk takes the package
# name from it); put it under package/ or feeds/luci/applications/.
# To pack an .apk without the SDK use ./build-apk.sh instead.

include $(TOPDIR)/rules.mk

PKG_VERSION:=1.0.0
PKG_RELEASE:=2

LUCI_TITLE:=LuCI app: per-device internet time control (time slots, daily allowance, domain lists)
LUCI_DEPENDS:=+luci-base +firewall4 +dnsmasq-full +conntrack +ucode-mod-uloop
LUCI_PKGARCH:=all

PKG_LICENSE:=Apache-2.0

define Package/luci-app-timectl/conffiles
/etc/config/timectl
endef

# luci.mk copies root/ as it is, modes included. Set them here so the service
# script is executable however the source tree was fetched or unpacked.
define Build/Prepare/luci-app-timectl
	chmod 0755 $(PKG_BUILD_DIR)/root/etc/init.d/timectl
	chmod 0755 $(PKG_BUILD_DIR)/root/etc/hotplug.d/ntp/30-timectl
	chmod 0600 $(PKG_BUILD_DIR)/root/etc/config/timectl
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
