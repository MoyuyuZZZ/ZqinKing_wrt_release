# 京东云雅典娜 AX6600（IPQ60xx 魔改 3G+128G）定制固件维护笔记

> **状态**：已落地独立单机型配置 `my_ax6600_libwrt`（纯 NSS 11.4），已通过 `config_preview`、`tests/build_config.sh` 与 `tests/runtime_files.sh` 校验。  
> **目标设备**：京东云雅典娜 AX6600（`jdcloud_re-cs-02`，高通 IPQ6018 + QCN9074）。  
> **实机魔改规格**：**3GiB RAM**（扩容）+ **~128GiB eMMC**（习惯挂载至 `/mnt`，具体分区待定）+ USB 3.0（后期可能外接 2.5G USB 网卡或随身 Wi-Fi/4G-5G 模块）。  
> **配置入口**：`wrt_core/compilecfg/my_ax6600_libwrt.ini` + `wrt_core/deconfig/my_ax6600_libwrt.config` + `wrt_core/deconfig/common/my_ax6600.config`。  
> **维护分支**：`my-ax6600-custom`（保持 `main` 干净以便同步上游）。

---

## 1. 硬件加速架构对比：有线 PPE + 无线 NSS vs 纯 NSS

高通 IPQ6018 芯片内部在 4 核 ARM Cortex-A53 主 CPU 之外，内置了**两套独立硬件加速引擎**：
- **PPE（Packet Processing Engine，`0x3a000000`）**：**硬件 ASIC 转发流水线**，位于片内有线交换与 EDMA 通路上，专门负责有线网口间的 L2 交换、VLAN、L3 路由、NAT、PPPoE 封装与硬件 QoS。
- **NSS（Network Subsystem，`0x39000000`）**：**双核 UBICOM32 可编程网络协处理器（NPU）**，运行高通闭源固件（本仓库为 `11.4`），负责无线 `ath11k` 卸载以及复杂协议/隧道/队列调度。

> **PPE 走 NPU 还是走 CPU？**  
> **PPE 是独立硬件引擎，不靠主 CPU 软转发。** 仅每个新连接的首包/握手经过主 CPU 完成 Netfilter/conntrack 建表与规则匹配，流表下发到 PPE 硬件后，后续数据包直接在 PPE 硬件线速转发，主 CPU 占用接近 0%。

### 1.1 本仓库双路线对比

| 维度 | `jdcloud_ipq60xx_immwrt`（有线 PPE + 无线 NSS） | `jdcloud_ipq60xx_libwrt`（纯 NSS / ECM） |
| --- | --- | --- |
| 上游源码 | `VIKINGYFY/immortalwrt`（`owrt`） | `LiBwrt/openwrt-6.x`（`25.12-nss`） |
| 有线加速方式 | 开源 PPE 驱动 + Linux 主线 Netfilter Flow Offload | 高通闭源/半闭源 **ECM + `qca-nss-drv`** 统一调度 PPE + NPU |
| 无线加速方式 | NSS Wi-Fi Offload（`nss_wifi_drv`） | NSS Wi-Fi Offload（全栈 NSS） |
| 硬件 QoS | `qca-ppe-qos`（PPE 硬件队列） | `sqm-scripts-nss`（NPU 算 `nssfq_codel`） |
| 状态观测 | `/sbin/cpuusage --ppe-nss` | `/sbin/cpuusage`（HWE + ECM 连接数） |
| 与 `fw4`/`OpenClash`/`PBR`/`Docker` 兼容 | 更贴近 OpenWrt 主线 Netfilter 架构，内核钩子更简洁 | ECM 生态最成熟，但钩子侵入性更强，复杂规则下需注意避免冲突 |
| 内存档位配置 | 跟随内核/驱动默认 | `nss.config` 显式配置 `IPQ_MEM_PROFILE` / `ATH11K_MEM_PROFILE` / `NSS_MEM_PROFILE` |

### 1.2 在你当前需求范围内的加速覆盖情况
- **会被 PPE / NSS 硬件加速**：原生 2.5G / 1G 有线口及 Wi-Fi 的普通直连上网、PPPoE 拨号、内网 TCP 服务端口映射（DNAT）。
- **不会走 L3 硬件加速（由主 ARM CPU 处理）**：OpenClash 代理流量（TUN/TProxy）、EasyTier 虚拟网卡加解密、TinyProxy 代理、Lucky / Nginx / Docker 容器反代、Samba4 文件共享、**以及所有通过 USB 接口接入的网卡流量**（无线客户端访问上述服务时，空口收发仍享 Wi-Fi NSS 卸载）。

### 1.3 USB 网卡能否被纯 NSS 覆盖？
- **结论：不能。** 无论纯 NSS 还是 PPE+NSS，硬件数据面仅直连片内以太网口（原生 1×2.5G + 4×1G）与片内/PCIe 无线芯片（`ath11k`）。
- **USB 2.5G 网卡（如 RTL8156/8156B，`kmod-usb-net-rtl8152`）**：数据必须经 xHCI USB 控制器进入主 CPU 软转发。IPQ6018 四核 A53 软转发可跑 1~1.8Gbps，但满载 2.5G 时 CPU 占用偏高；若只需单 2.5G WAN，优先使用**雅典娜原生 2.5G 网口**（原生口完整享受 PPE/NSS 硬件线速）。
- **随身 Wi-Fi / 4G-5G 模块（RNDIS / NCM / QMI / MBIM）**：带宽多在几十至数百 Mbps，CPU 软转发绰绰有余，不受无法进 NSS 的影响；实际使用时重点关注 USB 供电裕量与驱动完整度。

---

## 2. 魔改 3GiB RAM + 128GiB eMMC 专项规划

1. **Docker 预装策略（推荐直接预装 `=y`）**：
   - 本仓库 [docker.sh](file:///home/moyuyu/wrt_release/ZqinKing_wrt_release/wrt_core/modules/docker.sh) 在**编译期**给 `dockerd` 和 `luci-app-dockerman` 打了深度 `nftables` 后端补丁，预装进固件才能享受该补丁；
   - OpenWrt 每次 `sysupgrade` 会重置 rootfs 且内核 `vermagic` 变化，预装 Docker + 将 `data_root` 放在独立 eMMC 分区（如 `/mnt/data/docker`），以后云编译升级刷机后容器与镜像直接原地恢复，免去反复 `opkg` 重装与依赖冲突。
2. **内存档位与 `zram-swap`**：
   - 刷机后先用 `free -h` 确认 U-Boot/DTB 正常传递了 3GiB 内存；
   - 若选 `libwrt` 路线，可在 `debug` 模式核对 `target/linux/qualcommax/` 支持的最大 `IPQ_MEM_PROFILE` / `ATH11K_MEM_PROFILE` 档位（当前 `nss.config` 为兼容 512MB 机型设为 `256` / `512M` + `NSS_MEM_PROFILE_HIGH=y`）；
   - 3GiB RAM 下日常无需开启 `zram-swap`（避免无谓压缩占用 CPU，可保留 `=m` 备用）；`nf_conntrack_max` 可维持 `65535` 或按需放宽至 `131072`。
3. **128GiB eMMC 分区与 `/mnt` 挂载建议**：
   - 预留至少一个 **ext4** 数据分区挂载到 `/mnt/<分区>`（例如 `/mnt/data`），供以下服务共享：
     - Docker `data_root`（切勿使用 NTFS/exFAT/vfat 分区作为 Docker 存储！）
     - Nginx 临时上传目录：本仓库 [service_fixes.sh](file:///home/moyuyu/wrt_release/ZqinKing_wrt_release/wrt_core/modules/service_fixes.sh) 已预设 `client_body_temp_path /mnt/tmp;`，开机确保 `/mnt/tmp` 存在且可写即可防大文件上传爆内存 `/tmp`
     - AdGuardHome 配置/查询日志、Samba4 共享目录、OpenClash 持久化配置或大体积规则缓存

---

## 3. 配置装配机制与仓库级陷阱

最终 `.config` 由 [config.sh](file:///home/moyuyu/wrt_release/ZqinKing_wrt_release/wrt_core/modules/config.sh) 按顺序拼接（后写入覆盖先写入）：
```text
1. wrt_core/deconfig/<device>.config
2. wrt_core/deconfig/common/compile_base.config     （强制加载，不可移除）
3. wrt_core/deconfig/common/<fragment>.config       （按 CONFIG_FRAGMENTS + ADD - REMOVE 顺序）
```

### 必避坑点
1. **禁用 `compile_base.config` 里的包必须放在末尾自定义片段**（如 `wrt_core/deconfig/common/my_ax6600.config`），写在设备 `.config` 会被后面覆盖。
2. **`luci-app-quickfile` 已决定保留**：[post_config_fixes.sh](file:///home/moyuyu/wrt_release/ZqinKing_wrt_release/wrt_core/modules/post_config_fixes.sh) 会自动移除 `uhttpd`（`luci-light`），由 **Nginx** 承接 LuCI（默认监听 80 / 443）。后续与 **Lucky** 或 **Docker 反代** 共存时，必须明确 80/443 归属（例如把 LuCI Nginx 迁至高位端口，或由 Nginx / Lucky 统一反代）。
3. **保留 `luci-theme-vantage`**：[luci_fixes.sh](file:///home/moyuyu/wrt_release/ZqinKing_wrt_release/wrt_core/modules/luci_fixes.sh) 会清空其他主题，切勿移除。
4. **`re-cs-02` 的 `DEVICE_PACKAGES` 需清理**：上游硬编码了 `luci-app-cupsd`，建议建立独立单机型配置（只编 `jdcloud_re-cs-02`）将其移出。
5. **只通过 Kconfig 裁剪包，不改 `custom_feed.sh` / `verify.sh`**，以免破坏构建前置校验与补丁逻辑。

---

## 4. 个人定制软件包清单

### 4.1 明确需要保留 / 新增的软件

| 分类 | 需求项 | 对应 Kconfig / 片段 | 说明与注意事项 |
| --- | --- | --- | --- |
| 平台硬件 | 雅典娜三频 Wi-Fi | `ipq-wifi-jdcloud_re-cs-02`、`ath11k-firmware-qcn9074-ddwrt`、`kmod-ath11k-pci` | 缺一则 5.8GHz 失效 |
| 硬件加速 | NSS / PPE | `nss.config` 或 `nssppe.config` | 取决于选定 `libwrt` 还是 `immwrt` |
| 传输优化 | TCP BBR | `CONFIG_PACKAGE_kmod-tcp-bbr=y`（可选 `kmod-sched-fq`） | 配合开机 `sysctl` 持久化（见第 5 节） |
| 代理分流 | OpenClash 及依赖 | `CONFIG_PACKAGE_luci-app-openclash=y` + `kmod-tun` + `dnsmasq-full` + `iptables-nft`/`nftables` | `custom_feed.sh` 已同步源码；自动拉取 ruby/bash/curl 等依赖 |
| 轻量代理 | TinyProxy | `CONFIG_PACKAGE_tinyproxy=y`、`CONFIG_PACKAGE_luci-app-tinyproxy=y` | 默认 8888 端口；严禁无鉴权暴露至公网 |
| DNS 过滤 | AdGuardHome | `CONFIG_PACKAGE_luci-app-adguardhome=y`（`INCLUDE_binary=y` 或 `n` 待定） | 与 OpenClash 共存时需规划 DNS 端口链，防 53 端口冲突/环路 |
| 策略路由 | PBR | `CONFIG_PACKAGE_luci-app-pbr=y` | 与 OpenClash 共存时注意规则优先级与 fw4 标记 |
| 反代/DDNS | Lucky | `CONFIG_PACKAGE_luci-app-lucky=y` | 适合反代建站 + ACME 证书 + DDNS；注意与 Nginx 80/443 分工 |
| 异地组网 | EasyTier + ZeroTier | `easytier`、`luci-app-easytier`、`zerotier`、`luci-app-zerotier` + `kmod-tun` | `sysupgrade.conf` 已默认保留 `/etc/easytier` |
| 组播/IPTV | igmpproxy + msd_lite | `igmpproxy`、`msd_lite`、`luci-app-msd_lite` | `custom_feed.sh` 已内置 `msd_lite` |
| 容器平台 | Docker 及 MacVlan 依赖 | 完整 `docker_deps.config` + `luci-app-dockerman=y` + `docker-compose` + `kmod-macvlan` + `kmod-ipvlan` + `ip-full` | 预装进固件；支持直接平移 MacVlan（独立 `daemon.json` 需配 UCI `alt_config_file`）或切换原生 nftables Bridge |
| 文件与磁盘 | QuickFile + DiskMan + Samba4 + eMMC 健康 | `emmc.config`（`luci-app-quickfile`、`luci-app-diskman`、`luci-app-samba4`、`luci-app-emmc-health`、`sgdisk`、`resize2fs`、`smartmontools-drivedb`）+ `block-mount`、`kmod-fs-ext4`、`e2fsprogs`、`blkid`、`lsblk`、`mount-utils`、`swap-utils`、`parted`、`cfdisk`、`smartmontools` | 完整覆盖 eMMC 挂载、扩容与健康监控 |
| 面板控制 | LED 管理器 | `CONFIG_PACKAGE_luci-app-athena-led=y`、`luci-i18n-athena-led-zh-cn=y` | 雅典娜前面板点阵屏 |
| 局域网工具 | KMS + Etherwake | `CONFIG_PACKAGE_luci-app-vlmcsd=y`、`CONFIG_PACKAGE_luci-app-wol=y`、`CONFIG_PACKAGE_etherwake=y` | 含 CLI 与 LuCI |
| USB 驱动 | USB 网卡 + 4G/5G 随身模块 | 保留 `usb.config`（已含 `kmod-usb-net-rtl8152` 支持 RTL8156B 2.5G、`ax88179`、`rndis`、`huawei-cdc-ncm`、`ipheth`、`usbmuxd`、`acm`、`serial-qualcomm`、exFAT/NTFS3/VFAT），增补：`kmod-usb-net-cdc-ether`、`kmod-usb-net-cdc-ncm`、`kmod-usb-net-qmi-wwan`、`kmod-usb-net-cdc-mbim`、`kmod-usb-serial-option`、`usb-modeswitch`、`luci-proto-qmi`、`luci-proto-ncm` | 不含 USB Wi-Fi 无线网卡驱动 |
| 脚本与排错 | 迁移/运维/诊断 CLI | `bash`、`sshpass`、`wget-ssl`、`ca-bundle`、`ca-certificates`、`rsync`、`openssh-client`、`openssh-sftp-server`、`vim-full`、`htop`、`iperf3`、`ss`、`tcpdump`、`ethtool`、`conntrack`、`jq`、`curl`、`tar`、`unzip`、`xz-utils`、`default-settings*`、`luci-lib-ipkg`、`kmod-inet-diag`、`kmod-netlink-diag`、`kmod-tls`、`openssl-util`、`fuse-utils` | 覆盖定时脚本、断点续传迁移与网络排错；明确排除与 NSS 冲突的 `turboacc`/`nft-offload`/`bridger` 及 `bandix` |

### 4.2 可安全移除或禁用的非必要软件包

| 配置项 / 片段 | 来源 | 建议动作 | 原因 |
| --- | --- | --- | --- |
| `re-ss-01`、`re-cs-07`、`redmi_ax5-jdcloud` | `jdcloud_ipq60xx_*.config` | 单机型配置时移除 | 仅编译雅典娜 `re-cs-02` |
| `proxy` 片段（`luci-app-passwall`） | `proxy.config` | `REMOVE_CONFIG_FRAGMENTS=proxy` | 使用 OpenClash，去掉 PassWall 避免重复与规则冲突 |
| `luci-app-oaf` | `compile_base.config` | `# ... is not set` | 应用过滤驱动会干扰网络栈与硬件加速 |
| `luci-app-netwiz`（含 `i18n`） | `compile_base.config` | `# ... is not set` | 多后台守护进程，易干扰自定义网络/反代 |
| `luci-app-mosdns`、`luci-app-smartdns` | `compile_base.config` | `# ... is not set` | 已有 OpenClash + AdGuardHome，避免 DNS 链条过深与冲突 |
| `luci-app-cupsd` | 设备配置及 `DEVICE_PACKAGES` | 移出 `DEVICE_PACKAGES` 并禁用 | 无打印服务器需求 |
| `luci-app-autoreboot`、`coremark`、`qrencode` | `compile_base.config` | `# ... is not set` | 定时重启/跑分/二维码非必需 |
| `xl2tpd`、`proto-bonding`、`luci-proto-wireguard`、`luci-proto-relay` | 设备配置 / `compile_base.config` | `# ... is not set` | 无对应拨号/聚合/中继需求（已有 EasyTier） |
| 按需可选：`luci-app-upnp`、`luci-app-ttyd` | `compile_base.config` | 按个人习惯保留或关闭 | 手动端口映射 + SSH 习惯下可关闭减小暴露面 |

---

## 5. TCP BBR 编译与内核参数配置

### 5.1 Kconfig
```ini
CONFIG_PACKAGE_kmod-tcp-bbr=y
# 如需使用 fq 而非默认内置的 fq_codel，且确认内核未内置 CONFIG_NET_SCH_FQ，可补充：
# CONFIG_PACKAGE_kmod-sched-fq=y
```

### 5.2 开机持久化 `sysctl`
通过 `/etc/sysctl.d/99-bbr.conf` 或 [991_custom_settings](file:///home/moyuyu/wrt_release/ZqinKing_wrt_release/wrt_core/files/uci-defaults/991_custom_settings) 持久化：
```ini
net.core.default_qdisc = fq_codel   # 确认 sch_fq 可用后可改为 fq
net.ipv4.tcp_congestion_control = bbr
```
> 切勿关闭 `net.ipv4.ip_forward` 与 `net.ipv6.conf.all.forwarding`，否则 `dockerd` nftables 前置校验会报错拒绝启动。

### 5.3 验证命令
```sh
lsmod | grep tcp_bbr
sysctl net.ipv4.tcp_available_congestion_control net.ipv4.tcp_congestion_control net.core.default_qdisc
ss -tin state established | head -n 20
```

---

## 6. 场景流量路径总览（NSS/PPE vs BBR）

| 场景 | 流量段 | 走 NSS / PPE？ | 走路由器 BBR？ | 关键注意点 |
| --- | --- | --- | --- | --- |
| **OpenClash 代理** | 国内直连（原生口/Wi-Fi） | **走 NSS / PPE** | 不走 | 勿开软件流卸载 |
| **OpenClash 代理** | LAN → OpenClash（TUN/TProxy） | 不走 L3 硬件转发 | 感知弱 | 需 `kmod-tun`；规划好 OpenClash ↔ AdGuardHome DNS 顺序 |
| **OpenClash 代理** | OpenClash → 海外 TCP/TLS 节点 | 常规发包 | **走 BBR（明显受益）** | UDP 协议（Hysteria2/TUIC/QUIC）不走内核 TCP BBR |
| **路由器反代建站** | 公网 ↔ Lucky/Nginx/Docker 反代 | 不走 L3 硬件转发 | **走 BBR（核心受益）** | Docker 继承宿主机 `bbr`；规划好 80/443 与 LuCI Nginx 隔离 |
| **EasyTier 组网** | `tun` 加解密与虚拟路由 | **不走（CPU）** | 外层 **TCP/WSS 走 BBR**；UDP 不走 | 放行监听端口提高 P2P 打洞率；注意 MTU（~1380） |
| **内网 TCP 端口映射** | 公网 ↔ DNAT ↔ 内网服务器 | **走 NSS / PPE** | **不走路由器 BBR** | 需在**内网后端服务器**开 BBR；OpenClash 放行映射回包防断连 |
| **TinyProxy** | 客户端 ↔ 路由器 TinyProxy ↔ 目标 | 不走 L3 硬件转发 | **出站 TCP 走 BBR** | 建议仅监听 LAN / EasyTier 接口并开启鉴权 |
| **USB 2.5G / 随身 Wi-Fi** | 经 USB 接口的任意流量 | **不走 NSS / PPE（CPU）** | 仅本机终结 TCP 走 BBR | 原生 2.5G 口才走硬件加速；USB 口注意供电 |

---

## 7. 编译、预检与上游同步规范

### 7.1 上游同步工作流
```bash
# 首次添加上游源
git remote add upstream https://github.com/ZqinKing/wrt_release.git

# 同步干净的 main
git checkout main && git fetch upstream && git merge --ff-only upstream/main && git push origin main

# 变基个人分支
git checkout my-ax6600-custom && git rebase main && git push --force-with-lease origin my-ax6600-custom
```

### 7.2 本地预检命令（编译前必跑）
```bash
# 1. 秒级预览片段装配顺序
./build.sh my_ax6600_libwrt config_preview

# 2. 跑配置边界与运行时文件自动化测试
bash tests/build_config.sh
bash tests/runtime_files.sh

# 3. 跑到 make defconfig 核验最终 .config（含内存档位与关键包）
./build.sh my_ax6600_libwrt debug
grep -E "MEM_PROFILE|kmod-tcp-bbr|kmod-tun|openclash|tinyproxy|adguardhome|easytier|dockerman|docker-compose|lucky|samba4|vlmcsd|wol|pbr|diskman|quickfile|athena-led|rtl8152|qmi|mbim|oaf|passwall|cupsd" libwrt/.config
```

### 7.3 GitHub Actions 云编译步骤
1. 将当前 `my-ax6600-custom` 分支提交并推送到你的 Fork 仓库（`origin`）：
   ```bash
   git add wrt_core/compilecfg/my_ax6600_libwrt.ini \
           wrt_core/deconfig/my_ax6600_libwrt.config \
           wrt_core/deconfig/common/my_ax6600.config \
           wrt_core/files/uci-defaults/991_custom_settings \
           .github/workflows/build_wrt.yml \
           .github/workflows/release_wrt.yml \
           docs/my-ax6600-notes.md
   git commit -m "feat(device): add my_ax6600_libwrt custom profile"
   git push -u origin my-ax6600-custom
   ```
2. 打开 GitHub 仓库网页 → **Actions** 标签页（首次在 Fork 仓库使用需点击启用 Workflows）。
3. 在左侧选择工作流：
   - **Build WRT**（日常测试编译，固件以 Artifact 形式保留在本次运行页面底部）；或
   - **Release WRT**（编译并自动创建 GitHub Release，同时打包 `kmods_*.tar.gz`；需在仓库 `Settings → Actions → General → Workflow permissions` 勾选 `Read and write permissions`）。
4. 点击右上角 **Run workflow**：
   - **Use workflow from**：务必选择 **`my-ax6600-custom`** 分支！
   - **Device Model**：默认已选中 **`my_ax6600_libwrt`**；
   - `add_fragments` / `remove_fragments` 留空即可（所有定制已固化在配置中）。
5. 等待编译完成（首次无缓存约 40~70 分钟，有 ccache 缓存后约 15~30 分钟），下载 `jdcloud_re-cs-02` 的 `squashfs-sysupgrade.bin`（或首次刷机所需对应格式固件）。

---

## 8. 排错备忘

- **核验内存与存储**：`free -h`（确认识别 3GiB）、`lsblk -f` & `df -h`（确认 128G eMMC 分区与 `/mnt` 挂载及 `/mnt/tmp` 存在）。
- **核验硬件加速**：运行 `/sbin/nss_diag.sh` 及 `/sbin/cpuusage`（`immwrt` 加 `--ppe-nss`）。
- **OpenClash + AdGuardHome + PBR 共存排错**：
  - 推荐 DNS 链路（二选一，避免成环）：
    1. `dnsmasq (53)` → `AdGuardHome`（去广告/上游分流）→ `OpenClash`（或由 OpenClash 接管 53 并指定 AdGuardHome 为国内/上游 DNS，按 OpenClash Fake-IP/Redir-Host 模式严格匹配）；
    2. 确认三者端口互不重叠（常见 53 / 5353 / 7874）。
  - 外网访问端口映射/Lucky 建站不通时，优先排查 OpenClash 是否误劫持了入站回包，以及 PBR 规则是否覆盖了默认表。
- **LuCI / Lucky 80 & 443 端口冲突**：`netstat -tlpn | grep -E ":80|:443"` 检查占用进程（`nginx` vs `lucky` vs `docker-proxy`）。
- **Docker 启动失败**：`logread -e dockerd-init`，核查 `net.ipv4.ip_forward=1`、`net.ipv6.conf.all.forwarding=1` 与 `/mnt` 目标分区文件系统是否为 ext4/btrfs。
- **升级保留路径**：[target_fixes.sh](file:///home/moyuyu/wrt_release/ZqinKing_wrt_release/wrt_core/modules/target_fixes.sh#L169-L179) 默认在 `/etc/sysupgrade.conf` 保留 `/etc/AdGuardHome.yaml`、`/etc/easytier`、`/etc/lucky/`；若需额外保留 OpenClash 配置、Nginx 自定义反代配置或 `99-bbr.conf`，记得追加到 `/etc/sysupgrade.conf`。
