# github-hosts-fix

**GitHub**：https://github.com/DKQ857/github-hosts-fix ｜ **Gitee 镜像（国内访问更快）**：https://gitee.com/authdkq/github-hosts-fix

> 一个**只改 hosts** 的 GitHub 访问修复小工具。不提供、不包含、不依赖任何代理、VPN 或穿透通道。

Windows 上访问 `github.com` 时不时打不开，多数情况是「域名被解析到不可用的 IP」或「当前线路上的某些 GitHub 边缘 IP 握手被丢」。这个脚本做两件事：

1. **换 IP**：从可信来源（[GitHub520](https://github.com/521xueweihan/GitHub520)）与公共 DNS 收集候选 IP，逐个实测，只把**真正能完成 TLS 握手**的那一个写进 hosts；
2. **说清楚做不到什么**：当所有候选都握手失败（整域阻断窗口），脚本会明确告诉你「hosts 无解」，并给出合规替代通道，而不是继续瞎改。

## 它不做什么

- ❌ 不做代理、VPN、隧道、流量转发
- ❌ 不改 DNS 服务器、不装驱动、不注入进程
- ❌ 不修改 hosts 里 GitHub 之外的任何一行
- ❌ 不收集、不上传任何数据

## 原理与边界

hosts 只能解决「这个域名解析到哪个 IP」。它解决不了：

| 现象 | hosts 能否解决 |
|---|---|
| DNS 被污染，解析到错误/保留段 IP | ✅ 能 |
| 解析到已失效的 GitHub 边缘 IP | ✅ 能 |
| 特定 IP 的 TCP 443 不通 | ✅ 能（换 IP） |
| **TLS 握手按域名（SNI）被丢弃** | ❌ 不能，换任何 IP 都一样 |
| 跨境链路限速 / 大文件断流 | ❌ 不能 |

脚本遇到第 4 类情况会直接判定「整域阻断窗口」，不写盘、不乱改。

## 快速开始

```powershell
# 1. 以管理员身份打开 PowerShell（hosts 在系统目录）
# 2. 允许本次会话执行脚本
Set-ExecutionPolicy -Scope Process Bypass

# 3. 体检（只看不改）
.\fix-github.ps1 -DryRun

# 4. 修复
.\fix-github.ps1

# 5. 后悔了：还原最近一次备份
.\fix-github.ps1 -Restore
```

常用参数：

| 参数 | 说明 |
|---|---|
| `-DryRun` | 只扫描、只打印结论，不写 hosts |
| `-Restore` | 把最新一份 `hosts.bak-*` 还原回去 |
| `-TimeoutSec 8` | 单个 IP 的握手超时（默认 8 秒） |
| `-ExtraIp 1.2.3.4` | 额外加入候选（你有别的可信来源时用） |

## 它具体做了什么

1. 读 `%windir%\System32\drivers\etc\hosts`，取出当前的 `github.com` 行；
2. 先测当前状态，**已经能用就直接退出**（不乱改）；
3. 拉取可信列表 `https://raw.hellogithub.com/hosts`，加上内置后备池与 `-ExtraIp`，去重；
4. 用 TCP 443 预筛（600ms）过滤掉端口都不通的 IP；
5. 对活着的 IP **先预热 1 次**（线路上首次握手经常失败，这是最容易误判的地方），再实测 3 次打分；**只要成功过就会落盘**，同分取最快；所有 IP 全失败才判「整域阻断」；
6. 备份 `hosts.bak-yyyyMMdd-HHmmss` → 只替换 `github.com` 这一行 → `ipconfig /flushdns`；
7. 用真实请求复验 3 次，打印成功率与备份文件名。

## 失败时怎么办（合规替代）

| 需求 | 通道 |
|---|---|
| 取整个仓库源码 | `https://codeload.github.com/<owner>/<repo>/zip/refs/heads/<branch>` |
| 取单个文件 | `https://api.github.com/repos/<owner>/<repo>/contents/<path>`（`?ref=` 指定分支） |
| 浏览仓库页面 | [gitcode.com](https://gitcode.com)、[gitee.com](https://gitee.com) 的镜像仓库 |
| 单文件加速 | 在原始链接前加 `https://ghproxy.net/` |

这些走的是 GitHub 官方域名与公开镜像，不涉及任何越线手段。

## 安全与回滚

- 所有改动都在 `hosts`，备份与它同目录（`hosts.bak-*`），`-Restore` 可一键还原；
- 脚本不会删除 hosts 里的其它条目，也不会重排文件；
- 建议首次运行前自己再手动复制一份 hosts。

## 系统要求

- Windows 10 / 11（PowerShell 5.1 自带即可，无需安装 PowerShell 7）
- 必须管理员权限（写系统 hosts）
- 依赖系统自带 `curl.exe`（Windows 10 1803+ 已内置）

## 许可

MIT，见 [LICENSE](LICENSE)。请勿将本工具用于任何违反当地法律法规的用途。
