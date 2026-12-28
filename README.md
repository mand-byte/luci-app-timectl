# luci-app-timectl：按设备管控上网（OpenWrt 25.12）

给 OpenWrt 25.12（firewall4 / nftables / apk）写的 LuCI 插件。按设备划时间段，每个时间段选一种模式：

| 模式 | 效果 |
| --- | --- |
| 断网 | 只留 DHCP、DNS、对时、ping 路由器，别的都不通 |
| 只通白名单 | 只能访问所选域名列表里的网站 |
| 拦黑名单 | 所选域名列表里的网站上不了，别的照常 |
| 全放行 | 不限制 |

另外每条规则可以设“每日时长”，设备用 MAC 或 IP 绑定。

## 安装

前提：路由器是 OpenWrt 25.12，能上网（要从官方源下载依赖）。

1. 把 `dist/luci-app-timectl-1.0.0-r2.apk` 传到路由器（地址换成你路由器的）：

   ```sh
   scp -O dist/luci-app-timectl-1.0.0-r2.apk root@192.168.1.1:/tmp/
   ```

2. SSH 登录路由器执行：

   ```sh
   apk update
   apk add --allow-untrusted --cache-dir /tmp/apk-cache --cache-predownload /tmp/luci-app-timectl-1.0.0-r2.apk
   rm -rf /tmp/apk-cache
   ```

   这一步会：
   - 安装依赖 `conntrack`、`ucode-mod-uloop`；
   - 把 `dnsmasq` 换成 `dnsmasq-full`（域名名单要靠它，普通版不支持 nftset）。原来的 DHCP/DNS 设置保留，替换时家里的 DNS 和 DHCP 会重启几秒。
   - `--cache-predownload` 让 apk 先把包全部下载好再动手，避免换到一半断在中间。如果仍然报错，原样再执行一次即可。

3. 刷新 LuCI，菜单在“服务 → 上网管控”。装完默认**没有启用**，不会改变任何上网行为。

4. 先看一眼“系统 → 系统 → 时区”对不对。时间段按路由器的本地时间算，状态页会显示路由器当前时间。

升级到新版本用同一条 `apk add` 命令装新的安装包即可，设置保留。

## 怎么配

以“学习平板周一到周五 19:00–21:00 只通白名单，周末 14:00–18:00 拦黑名单并限 1 小时，其余时间断网”为例：

1. **域名列表**：建“学习网站”（填学习要用的域名）和“视频网站”（填要拦的域名）。填 `example.com` 就包含它的所有子域名，也可以直接填 IP 或网段。
2. **设备规则**：添加规则，名称“学习平板”，设备选平板的 MAC，其余时间选“断网”，每日时长填 60。
3. **时间段**：添加两条，规则都选“学习平板”：
   - 周一至周五，19:00–21:00，只通白名单，列表“学习网站”；
   - 周六周日，14:00–18:00，拦黑名单，列表“视频网站”。
4. **基本设置**里打开“启用”，点“保存并应用”。
5. 到“状态”页看每条规则当前的模式。

**未绑定的设备**页管的是没绑到任何规则的设备（包括用随机 MAC 重新连进来的平板）。默认不启用。要启用，先把家里其他设备各绑到一条“全放行、无时间段、不限时长”的规则上（这样的规则等于白名单设备，插件完全不碰它），否则它们也会被管住。

## 行为细节

**时间段**
- 每分钟整点切换一次，开始时间算在内，结束时间不算。19:00–21:00 就是 19:00:00 到 20:59:59。
- 结束早于开始表示跨到第二天，星期按开始那天算。开始和结束相同表示全天。不选星期表示每天。
- 不在任何时间段里，用规则的“其余时间”模式。
- 同一条规则的时间段重叠时，每个都要满足：有“断网”就断网；白名单和黑名单同时生效时，只有在白名单里、又不在黑名单里的才通，也就是黑名单优先。
- 模式切换时会清掉这台设备已经打开的连接，正在放的视频会断，不会拖到自己结束。开了“软件流量分载”也一样。
- 在受限的模式下（断网、白名单、黑名单），一个地址第一次出现后的下一个整分钟，它已有的连接也会被清一次（每个地址每个时段只一次）。这是为了清掉它被识别之前建立的连接，表现为设备刚连上时个别 App 重连一下。

**每日时长**
- 只在“拦黑名单”和“全放行”时计时，“只通白名单”的时间不计。时间段和时长都满足才放行。
- 按分钟统计这台设备的流量，一分钟达到“活跃判定”（默认 200 KB）才算用了这一分钟，待机时的零星后台流量不计。
- 用完后断网，到“每日时长清零时间”（默认 00:00，可改）恢复。状态页可以手动清零。
- 已用时长存在路由器闪存里（`/etc/timectl/state.json`，用的过程中每 5 分钟写一次，用完时和停止服务时立即写）。重启不会清零，突然断电最多少算最近 5 分钟。
- 路由器时间倒退（比如重启后还没对时）不会清零。

**域名名单**
- dnsmasq 把名单里域名解析出来的 IP 记到 nftables 的集合里，防火墙按 IP 放行或拦截。所以设备必须用路由器做 DNS。
- 为此，被管控设备发往别处的 DNS（53 端口）都会被转给路由器回答，设备里手动改 DNS 没用。
- “拦黑名单”模式下另外拦掉 DNS-over-TLS（853 端口）和一批公共 DNS / DoH 服务器（列表在 `/usr/share/timectl/resolvers.list`，可以自己加）。
- “只通白名单”和“断网”模式下，设备访问不了路由器自己的管理页面和其他端口。
- 每天 04:30 清空一次记下的 IP 并让 dnsmasq 清缓存，避免失效的 IP 越积越多。
- 和别的插件共存：dnsmasq 对一个域名只认一条名单配置。别的插件（比如 HomeProxy 的 gfwlist 模式或自定义代理域名）也给同一个域名写了名单时，本插件会把对方的集合一并写进自己的那条配置（`00-timectl.conf`，排在最前先被读取），两边都照常生效。对方的名单变了，一分钟内自动跟上。如果有配置文件排在它前面又列了同一个域名，状态页会提示。

**绑定**
- 按 MAC 绑定时，这台设备的 IPv4 和 IPv6 都受管。
- 按 IPv4 地址绑定时，插件会从流量里记下这个 IP 对应的 MAC，它的 IPv6 流量也受同一条规则管。
- 同一台设备同时出现在两条规则里时，前一条生效，状态页会提示。

**启用、停用**
- 关掉“启用”或停止服务后，防火墙表 `inet timectl` 和 dnsmasq 的配置片段都会删掉，路由器恢复原样。
- 插件自己的规则放在独立的表里，不改 fw4 的规则，防火墙重启不影响它。

## 已知限制

- 只管得到经过这台路由器的流量。连邻居 Wi-Fi、手机热点，路由器管不到。
- 黑名单永远拦不全：自带 DNS 的 App（很多视频 App 用 HTTPDNS）、直接用 IP 的连接拦不住；和被拦网站共用 IP 的其他网站会被连带拦掉。要严就用白名单。
- 白名单按 IP 放行，和白名单网站共用 IP 的其他网站也能通。
- 白名单时段里，如果系统的联网检测域名不在名单里，平板可能显示“已连接但无法上网”，个别系统会因此自动换别的 Wi-Fi。遇到的话把该品牌的检测域名加进白名单。
- 设备换 MAC（随机 MAC）就不再匹配按 MAC 绑定的规则，要靠“未绑定的设备”兜底。
- 域名名单依赖路由器自带的 dnsmasq 做 DNS。如果 53 端口交给了 AdGuard Home、SmartDNS 之类，名单不会生效。HomeProxy 这种仍由 dnsmasq 监听 53 端口、只是把上游指向自己的插件不受影响。
- 路由器重启后、NTP 对上时之前的那几秒，按重启前的时间判断。
- 硬件流量分载（hardware flow offloading）下，每日时长的流量统计取决于硬件是否上报计数。

## 卸载

```sh
apk del luci-app-timectl
rm -rf /etc/timectl /etc/config/timectl
```

`apk del` 会先停服务、删掉防火墙表和 dnsmasq 配置片段。`dnsmasq-full` 会留着，它是普通版的超集，不用换回去。

## 依赖

`luci-base`、`firewall4`（带来 nftables、kmod-nft-fib、kmod-nft-nat、ucode 及其 fs/uci/ubus 模块，默认固件都有）、`dnsmasq-full`、`conntrack`、`ucode-mod-uloop`。

## 目录

```
root/etc/config/timectl                    默认配置
root/etc/init.d/timectl                    服务脚本（procd）
root/etc/hotplug.d/ntp/30-timectl          对时后立即重新判断时间段
root/usr/share/timectl/main.uc             后台程序
root/usr/share/timectl/resolvers.list      公共 DNS / DoH 列表
root/usr/share/ucode/timectl/*.uc          时间段计算、配置读取、nft 规则生成、dnsmasq 配置
root/usr/share/luci/menu.d、rpcd/acl.d     菜单和权限
htdocs/.../view/timectl/{status,config}.js 状态页和设置页
Makefile                                   在 OpenWrt SDK 里编译用
build-apk.sh                               不用 SDK 直接打 apk 包
tests/                                     测试
dist/                                      打好的安装包
```

## 编进固件

自己从源码编译 OpenWrt 25.12 固件时，把本仓库放到源码树的 `package/luci-app-timectl`（目录名必须是这个），在 `./scripts/feeds install -a` 之后执行：

```sh
git clone --depth 1 https://github.com/mand-byte/luci-app-timectl.git package/luci-app-timectl
```

然后在 `.config` 里选上插件，并把 `dnsmasq` 换成 `dnsmasq-full`（两个不能同时选）：

```
CONFIG_PACKAGE_luci-app-timectl=y
# CONFIG_PACKAGE_dnsmasq is not set
CONFIG_PACKAGE_dnsmasq-full=y
```

`conntrack`、`ucode-mod-uloop` 会作为依赖自动选上（`conntrack` 来自 packages 软件源）。编进固件后同样默认不启用。

## 自己打包

改了代码后重新打包（需要 apk-tools 3 的 `apk` 程序，以 root 运行）：

```sh
sh build-apk.sh
```

或者在放好源码的 OpenWrt SDK / 源码树里执行 `make package/luci-app-timectl/compile`。

## 测试

**没有在真路由器上跑过，完整的固件编译也没跑过。** 做过的测试都在 `tests/`，用的是真实的 nftables 1.1.6、dnsmasq 2.91（都和 25.12.4 同版本）、conntrack 1.4.8 和按 25.12.4 固定版本编译的 ucode，跑在普通 Linux 上：

| 测试 | 内容 | 结果 |
| --- | --- | --- |
| `run-tests.sh` | 用网络命名空间搭“路由器 + 三台设备 + 外网”，逐项检查四种模式、DNS 转向、到点切断、每日时长、时间段重叠、和别的插件的 dnsmasq 名单共存、重载、自愈、停用清理 | 119 项全过（带 IPv6，6.8 内核虚拟机） |
| `offload-test.sh` | 同样的网络加上 fw4 式的软件流量分载：到点仍能切断已分载的连接，已分载的流量仍计入时长 | 11 项全过（同一虚拟机） |
| `luci-harness.js` | 在 jsdom 里用 LuCI 自己的前端代码（openwrt-25.12 分支 74927c2）加载两个页面，检查渲染、添加、校验和保存；原样和经 LuCI 编译时的压缩工具处理后各跑一遍 | 37 项全过 |

另外做过的核对：

- 用 apk-tools 3.0.5 和假的软件源模拟安装、升级和卸载：安装时 `dnsmasq` 被换成 `dnsmasq-full`、依赖一并装上、原有 `/etc/config/dhcp` 保留；卸载时插件和它带来的依赖被移除。
- 在 OpenWrt v25.12.4 源码树里（软件源按固件编译流程配置）：`make defconfig` 后插件和依赖保持选中，单独编译本包得到的内容和 `dist/` 里的安装包一致。
- 和 HomeProxy 的配合只按它的源码核对过（DNS 劫持同样指向 dnsmasq，转发规则排在本插件的过滤之后），名单共存用一个模拟的“另一个插件”测过，没有和真的 HomeProxy 一起跑过。

没有验证过的（都要在真路由器上才能确认）：

- 服务脚本在 procd 下的启动、停止、开机自启，以及对时后的触发脚本；
- 从官方软件源真实安装（包括替换 dnsmasq 的过程）、完整的固件编译；
- LuCI 页面在真浏览器、真 rpcd 权限下的表现；
- 路由器的 6.12 内核（测试用的是 6.8 和 6.18 内核）；
- 和 HomeProxy、TurboACC 同时运行，硬件流量分载。

所以第一次启用时建议先只绑一台设备试，确认无误再加别的。
