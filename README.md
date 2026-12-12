# xy：VLESS + xHTTP + TLS 管理脚本

提供安装/更新、添加用户、删除用户、查看用户及链接、彻底卸载、重启 Xray 服务、更新域名及证书、退出八项菜单。首次运行且不存在配置时自动进入安装流程。

适用于 Debian 12（bookworm）和 Debian 13（trixie）、systemd、普通 Linux VPS。两个版本均已通过 amd64 容器中的真实 systemd 集成测试；其他发行版及架构未验证。也保留 apt、dnf/yum 分支。不能在 Windows、未运行 systemd 的容器或 OpenWrt 上直接安装。

## 一键安装

在 Debian 12 或 Debian 13 的 SSH 终端中复制执行：

```bash
bash -o pipefail -c 'curl -fsSL https://raw.githubusercontent.com/brian952700/xhttp/main/install.sh | bash'
```

支持 root 用户直接运行；普通用户需要 sudo 权限，安装时会提示输入密码。安装入口会下载并检查 `xy.sh`，安装到 `/usr/local/bin/xy`，然后自动打开交互菜单。

如果提示 `curl: command not found`，或系统缺少 CA 证书，请先手动安装，再执行上面的一键命令。Debian 12/13 使用 root 执行（普通用户在命令前加 `sudo`）：

```bash
apt-get update && apt-get install -y curl ca-certificates
```

进入首次安装或选择菜单 1 后，仍会自动安装 jq、OpenSSL、socat、cron 等其他依赖。普通用户需要已有 sudo 权限；没有 sudo 时请使用 root。

安装后打开管理菜单：

```bash
sudo xy
```

root 用户直接输入 `xy` 即可。再次执行一键安装命令会更新管理脚本并打开菜单，不会清空用户；如需安装/更新 Xray 环境，在菜单选择 1。

[查看安装入口 install.sh](https://github.com/brian952700/xhttp/blob/main/install.sh) · [查看主脚本 xy.sh](https://github.com/brian952700/xhttp/blob/main/xy.sh)

### 手动安装（可选）

也可以将 `xy.sh` 上传到服务器，在文件所在目录执行：

```bash
bash -n xy.sh
sudo install -o root -g root -m 0755 xy.sh /usr/local/bin/xy
sudo /usr/local/bin/xy
```

如果已经是 root，可省略 `sudo`。文件是 UTF-8、LF 换行；不要用 `sh xy.sh`。主脚本 `xy.sh` 需要交互输入，不能直接通过管道执行；上面的一键安装入口 `install.sh` 已单独将菜单连接到终端。

首次安装填写域名、监听端口和 xHTTP 路径，默认端口 443，默认路径 `/`。初始用户仍为 `admin`，UUID 从 Linux 内核随机 UUID 接口获取。安装后将输出的 `vless://` 链接导入支持 VLESS、xHTTP、TLS 的客户端。

域名 A/AAAA 记录需正确指向服务器；有 AAAA 记录时，IPv6 也必须可达。安全组和防火墙需允许公网 TCP 80（证书申请及续期）以及选定的节点 TCP 端口。脚本不会自动修改防火墙。80 端口不能用作节点监听端口，因为 standalone 证书验证需要它。服务器还需能够访问 Debian 软件源、GitHub 和证书签发服务。

## 重启服务与更新域名/证书

菜单顺序保持为 1 安装/更新、2 添加用户、3 删除用户、4 查看链接、5 卸载、6 重启 Xray、7 更新域名及证书、8 退出。

- 选择 **6. 重启 Xray 服务** 时，脚本先以实际服务身份校验配置，随后重启。每隔约 0.25 秒检查一次，连续四次观察到同一主进程持有配置的 TCP 监听端口，并确认服务处于运行状态，才报告成功。主动重启会短暂中断连接。
- 选择 **7. 更新域名及证书** 时，输入新域名，或留空以保留当前域名、仅更新证书。保留域名时可选择强制重新签发，默认不强制，避免触发 CA 限额。

新域名的 A/AAAA 记录须指向服务器，公网 TCP 80 必须可达且未被其他服务占用。脚本会检查证书有效期、域名、公私钥与配置，确认通过后部署。保留当前域名且不要求强制签发时，若证书和运行状态均未变化，会跳过重启。部署失败时尝试恢复原域名、配置、证书及服务，撤回本次切换新增或重新启用的续期任务。用户、UUID、端口和 xHTTP 路径保持不变。换域名成功后，请将新链接导入客户端。

每个域名单独暂存证书，续期时只部署当前域名。换域名成功后，脚本会尝试停止旧域名续期，显示新链接，再询问“是否清理旧域名证书？[y/N]”。回车保留存档。请先确认客户端能使用新链接连接，再选择 y。清理会移除旧域名的证书存档与暂存文件，之后切回需重新申请证书。若停止续期失败或路径异常，脚本会拒绝清理。共享 acme.sh 环境、其他域名证书和 DNS 记录会保留。

## 终端界面

菜单显示服务状态和当前域名，按操作分组留白，不自动清屏。标题和阶段提示为青色，成功信息及独立一行的导入链接为绿色，服务器地址与 TLS 域名为粉色，参数为浅蓝色，确认/提醒为黄色，错误为红色，辅助说明为灰色。

导出节点时只显示用户名和 VLESS 链接。链接保持独立一行，方便直接复制。菜单 4 在共享锁下读取配置，依赖 jq 和 flock，无需启动 Xray 或联网。删除用户会在提交前核对原 UUID，卸载会复核配置和域名。如果另一个 SSH 窗口已改变操作目标，脚本会取消本次操作。

首次安装先检查依赖，再收集节点信息。输入错误时可就地重试，确认页回车继续、N 取消、E 重新填写。确认后才安装 Xray 并准备证书，取消时已安装的系统依赖保留。阶段标题和进度条在同一行，结束后集中显示运行状态、用户名、VLESS 链接和管理命令。首次安装若在部署前失败，脚本会尝试停用本次新建的服务、清理空配置并提示选择 1 重试，保留已下载的核心。

首次安装和菜单 1 实时显示依赖、Xray 和证书命令的输出，并标记已完成的安装阶段。脚本直接下载文件时使用 curl 的进度条。其他菜单在交互终端中收起例行成功输出，失败时显示错误并保留退出码。需要详细输出时运行 `sudo env XY_VERBOSE=1 xy`。重定向输出、`TERM=dumb` 或设置 `NO_COLOR`（包括空值）时关闭管理界面颜色，例如 `sudo env NO_COLOR=1 xy`；第三方安装器自己的输出不由本脚本配色控制。不会清除终端中的历史结果和链接。

## 旧脚本升级

重新执行一键命令即可更新管理脚本。选择菜单 1 检查 Xray 版本并应用环境更新，保留域名、端口、路径、用户和 UUID。

成功部署后，脚本在 `/run/xy/deployed.sha` 记录文件摘要和进程状态。增删用户、主动重启或换证成功后也会更新该记录。再次选择 1 时，只有运行进程、监听端口、服务单元、核心、数据文件、配置、域名和证书均通过检查，才会跳过重启。记录缺失或状态不一致时会走完整部署流程。重启服务器后首次更新可能重启 Xray。

兼容原来的 `/usr/local/etc/xray/config.json`、`/etc/xray-cert/server.crt`、`server.key` 和 `domain.txt`。只支持脚本管理的单入口配置，不支持 DynamicUser。

新安装使用独立 ACME 目录 `/etc/xray-cert/acme`。定时任务写在 `/etc/cron.d/xy-acme`，按服务器时间每天 03:17 调用 `xy --renew-cron`，与菜单共用操作锁。旧版共享环境 `/root/.acme.sh` 沿用原来的定时任务。按域名查找有效配置，优先于停用存档。如果同一域名存在多份同等优先级的配置，脚本会停止并提示核对。交互时每个环境成功检查 acme.sh 更新后 24 小时内跳过重复检查。该记录在重启后清空，定时续期和自动升级照常执行。

## 配置与回滚保护

- 使用 `xray run -test -config` 校验配置。
- 使用 `jq --arg` 处理用户名、UUID、路径，避免把输入拼成 jq 程序或 sed 替换表达式。
- 配置先生成候选文件，检查通过后替换；服务启动失败时恢复原配置/证书并尝试恢复先前服务状态。
- 续期先写暂存证书；验证有效期、域名和公私钥匹配，并用实际 Xray 服务身份检查配置读取权限。
- 证书目录由 root 持有；读取组按 systemd 实际服务身份确定，不再假定 `nobody:nogroup`。
- 用私有临时文件和操作锁，防止两次管理操作同时覆盖配置。
- 不吞掉配置检查错误；只有检查和服务状态检查均成功才报告部署完成。
- 保留至少一个用户；连接链接的路径和用户名备注进行 URL 编码。
- 卸载删除 Xray 配置和本脚本的专用证书环境，保留共享的 `/root/.acme.sh`。对复用的旧 ACME 环境只停止当前域名续期，证书存档保留在共享目录中。

## 日志与验证

安装后可运行：

```bash
sudo xray run -test -config /usr/local/etc/xray/config.json
sudo systemctl status xray --no-pager
sudo journalctl -u xray -n 50 --no-pager
```

续期回调日志在 `/var/log/xray_cron_error.log`，专用 ACME 任务日志在 `/var/log/xy-acme.log`。回调开始或专用任务结束时检查相应文件，达到 1 MiB 后轮转，保留一份后缀为 `.1` 的历史日志。

2026 年 12 月 12 日，[Debian 12 和 13 集成测试](https://github.com/brian952700/xhttp/actions/runs/48935620907)使用 amd64 容器、真实 systemd 和 Xray 26.11.9，升级与回滚测试从 26.10.31 开始。两套系统各记录 98 条通过结果，两个上游接口检查也已通过。

[2026 年 10 月 31 日的 Debian 12 测试](https://github.com/brian952700/xhttp/actions/runs/41163876774)使用 Xray 26.10.29。迁移前的 Debian 13 测试使用 Xray 26.3.27。

本次验证包括以下操作。

- 检查 Bash 语法和 ShellCheck 错误，逐字节比对公开下载内容与被测提交。
- 在交互终端执行本页的一键安装命令，验证 root 安装及普通用户通过 sudo 打开菜单。
- 添加和删除含特殊字符的用户名，至少保留一个用户，升级后核对已有设置和 UUID。
- 真实 Xray 服务启动、端口归属、开机启用、首次失败重试，以及通过专用定时入口执行模拟续期。
- 通过真实 Xray 客户端与服务端完成本地 VLESS + xHTTP + TLS 代理传输。
- 拒绝非法配置，在端口冲突或升级启动失败时恢复旧文件和服务，验证恢复后的本地代理传输。
- 验证同版本更新和未变化的证书不会重复重启，验证外部配置变化、证书密钥不匹配、并发确认失效、旧域名续期恢复和日志轮转。
- 卸载清理脚本、配置、证书与专用 cron，同时保留共享 ACME 目录。

证书测试使用自签名证书和 ACME 测试替身。测试会主动调用 `--renew-cron` 验证加锁、回调、部署及失败重试，**未验证公网 ACME 签发、真实定时触发、域名解析或 VPS 防火墙**。首次部署仍需使用自己的域名完成证书申请和外部客户端连接验证。CI 中普通用户使用免密 sudo，未覆盖交互输入 sudo 密码。

脚本或测试文件变更会自动触发验证，也可在 [Actions 页面](https://github.com/brian952700/xhttp/actions/workflows/debian13.yml)手动运行。固定版本集成测试和 GitHub 版本接口检查相互独立。后者记录 `/releases/latest` 和 `/releases` 的 HTTP 状态及限流响应头。GitHub Raw 缓存若暂时返回旧文件，测试会短暂等待并重新下载，最终仍须与提交内容完全一致。

已有官方安装且核心与服务文件齐全时，菜单 1 会在检查旧配置和域名后备份核心、GeoIP/Geosite 文件、配置和证书，保留原有服务单元。升级失败时尝试恢复这些文件及服务的运行和启用状态。首次安装或缺少核心、服务文件时走安装流程。回滚范围不包括 apt/dnf 软件包和 acme.sh 升级。服务重启会短暂中断连接。多文件替换无法保证突然断电或 SIGKILL 时完整回滚。若自动恢复失败，脚本会显示并保留备份目录。进程及监听检查不能代替外部客户端的端到端验证。

实际安装时仍由上游安装器查询 Xray 最新版本。GitHub API 限流可能导致查询失败，固定版本仅用于自动测试。

## 核对依据

- Xray 的测试参数属于 run 子命令：[Xray run.go](https://github.com/XTLS/Xray-core/blob/main/main/run.go)。
- Xray 官方服务用户、安装/卸载方式：[Xray-install](https://github.com/XTLS/Xray-install)。
- acme.sh 支持自定义 home、独立部署证书、续期后执行 reloadcmd：[安装文档](https://github.com/acmesh-official/acme.sh/wiki/How-to-install)、[项目说明](https://github.com/acmesh-official/acme.sh)。
- Debian 13 软件包：[cron](https://packages.debian.org/trixie/cron)、[util-linux](https://packages.debian.org/trixie/util-linux)。
