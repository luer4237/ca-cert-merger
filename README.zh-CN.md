# ca-cert-merger

简体中文 | [English](README.md)

> 一个 Magisk / KernelSU 模块，把 `/data/local/cacerts` 目录下的所有证书合并进 Android 系统 CA 库。

[![平台](https://img.shields.io/badge/平台-Magisk%20%7C%20KernelSU-blue)]()
[![Android](https://img.shields.io/badge/Android-14%2B-green)]()

在手机上的 WebUI 里直接增、查、启停证书——不用 `adb`、不用重新打包、不用手工改名。
整个过程**不写任何物理分区**：合并结果放在 `tmpfs` 里，重启即消失。

---

## 工作原理

```
/data/local/cacerts/*            系统 CA 库（149 张）
          │                                │
          └──────────────┬─────────────────┘
                         ▼
               tmpfs：149 + N 张证书
                         ▼
             bind 挂载覆盖真实证书目录
                         ▼
    注入到 init + zygote 的 mount namespace
```

开机时，`post-fs-data.sh` 在 zygote 启动任何 app 之前运行：

1. 在 `/data/local/tmp/ca-cert-merger-{apex,system}` 创建 `tmpfs`
2. 把**系统原有的**证书全部拷进去（不会丢掉任何一张）
3. 再把 `/data/local/cacerts` 里的自定义证书叠加进去
4. 修正属主、权限和 SELinux 标签，与目标目录保持一致
5. `bind` 挂载覆盖到两个系统 CA 库
6. 在 `init` 和 `zygote` 的 mount namespace 里重复执行一次 bind
7. 卸载 tmpfs 源目录——bind 自己持有引用，所以合并结果依然有效
8. 重启后 tmpfs 消失，系统分区从未被写过

两个库都要挂，因为 Android 14+ 把真正的信任库搬进了 APEX：

| 路径 | 使用者 |
|---|---|
| `/apex/com.android.conscrypt/cacerts` | Conscrypt —— Java `SSLContext`、OkHttp、WebView、绝大多数 app |
| `/system/etc/security/cacerts` | 硬编码该路径的客户端 —— Flutter/dart:io 的 `HttpClient`、部分 native BoringSSL 构建 |

## 运行环境要求

- Magisk ≥ 20.4 或 KernelSU
- Android 14+（APEX 库检测是条件式的，旧版本仍能通过 `/system` 工作）
- Root 权限

## 安装

```sh
# 打包
cd modules && ./build.sh ca-cert-merger

# 安装
adb push local/ca-cert-merger.zip /data/local/tmp/
adb shell 'su -c "/data/adb/ksud module install /data/local/tmp/ca-cert-merger.zip"'
adb reboot
```

首次开机会创建 `/data/local/cacerts`，权限为 `shell:shell 0775`，因此 `adb push` 无需 `su` 就能写入。

## WebUI

仅 KernelSU 支持（Magisk 没有 WebUI）。安装并重启后，KernelSU 管理器里的模块卡片会出现「打开」按钮。

三个标签页：

**我的证书** —— `/data/local/cacerts` 下的每个文件占一行，显示解析出的 CN、文件名和 hash。右侧开关控制该证书是否启用。

**＋ 导入证书** —— 从手机选择一个或多个证书文件，直接写入 `/data/local/cacerts` 并立即显示。支持 PEM / DER / PEM 多证书 bundle。文件名会被清洗成 `[A-Za-z0-9._-]`（剥离路径分隔符、给点开头的文件加前缀）。超过约 1 MB 的文件会被拒绝，以免超出 shell 参数长度上限。导入后**不会自动合并**，需要点「重新合并」或重启才生效。

**×（删除）** —— 每行右侧的删除按钮，二次确认后移除该文件，并自动重新合并，使该证书立刻不再被信任。文件名在拼进 shell 命令前同样经过 `[A-Za-z0-9._-]` 白名单校验。

**系统证书** —— 浏览系统库里已有的证书。hash 列表瞬时加载，证书名称由后台预热缓存填充（见下文）。同样带开关：关掉某张就把它从合并结果里排除（适合用更小的信任库测试客户端，或屏蔽不想信任的 CA）。

**日志** —— 显示合并日志最后 100 行。

另外还有状态卡（用户证书数、合并后总数、两个库的挂载状态）和**重新合并**按钮——立即重跑合并，无需重启。

### 证书格式

模块会自行解析每个文件并算出所需的 `<subject_hash_old>.0` 文件名：

| 输入 | 说明 |
|---|---|
| PEM（`.pem` `.crt` `.cer`） | 单张证书 |
| PEM bundle | 多张拼接的证书——逐张拆开分别合并 |
| DER（二进制） | 自动识别，不需要扩展名 |
| 任意文件名 | 名字无关紧要，hash 从证书内容计算 |

解析是纯 shell 实现的（`od` + `awk` + `md5sum`）——原生 Android 没有 `openssl`。已用系统全部 150 张证书验证：hash 与文件名 100% 一致。

### CLI

网页只是 `cli.sh` 的一层壳，这些命令在 shell 里也能直接用：

```sh
sh /data/adb/modules/ca-cert-merger/cli.sh status       # key=value 状态
sh /data/adb/modules/ca-cert-merger/cli.sh users        # 用户证书 + 元数据 + 开关状态
sh /data/adb/modules/ca-cert-merger/cli.sh system 300   # 系统证书列表
sh /data/adb/modules/ca-cert-merger/cli.sh sysmeta HASH # 按 hash 解析单张系统证书
sh /data/adb/modules/ca-cert-merger/cli.sh warm         # 预热元数据缓存
sh /data/adb/modules/ca-cert-merger/cli.sh syslist      # 缓存进度与内容
sh /data/adb/modules/ca-cert-merger/cli.sh meta PATH    # 解析单个文件
sh /data/adb/modules/ca-cert-merger/cli.sh toggle HASH  # 按 hash 启停证书
sh /data/adb/modules/ca-cert-merger/cli.sh apply        # 立即重新合并（当前挂载）
sh /data/adb/modules/ca-cert-merger/cli.sh reboot soft  # KernelSU 软重启（重跑 post-fs-data）
sh /data/adb/modules/ca-cert-merger/cli.sh reboot full  # 完整重启
sh /data/adb/modules/ca-cert-merger/cli.sh log 40
```

被关闭的证书以每行一个 hash 的形式存在 `/data/local/cacerts/.disabled` 里。

### 改完证书后重启

导入、删除或切换开关后，WebUI 会询问是否重启：

- **立即软重启** —— `ksud soft-reboot`。KernelSU 会重跑 `post-fs-data`，于是整套合并（包括新增/删除的证书和 namespace bind）都会重建，**无需重启 Android/Zygote**。最快、打扰最小。
- **完整重启** —— 普通 `reboot`。
- **稍后重启** —— 关闭弹窗，什么都不做。

两条重启命令都以脱离进程的方式启动（`nohup ... &`）并延迟 1 秒，让 WebUI 的 exec 桥在系统停止前先返回。上面列出的 CLI 命令也能直接调用它们。

### 元数据缓存

打开 WebUI 会触发 `warm`，把解析好的系统证书元数据缓存到 `/data/local/tmp/.ccm-warm/`。这个路径在 `/data` 分区上，所以缓存**跨重启保留**——它不是 tmpfs。

| 文件 | 内容 |
|---|---|
| `meta.tsv` | `hash \t CN \t issuer \t notAfter`，每张证书一行（解析时流式写入） |
| `index.tsv` | 指纹索引：`hash \t size \t source` |
| `ver` | `CACHE_VER=1` —— 版本号变化时缓存失效 |
| `done` | 完成标记 |
| `lock.d/` | 原子 `mkdir` 锁 + 时间戳（5 分钟超时） |

每次 `warm` 用一次 `find -printf` 扫描当前证书库（约 0.07 秒），再与 `index.tsv` 对比：

| 情况 | 动作 |
|---|---|
| 版本 / 索引 / 正文缺失 | 全量重建（约 40 秒，后台） |
| 指纹完全一致 | `already done` —— 不做任何事（约 0.3 秒） |
| 少量证书新增 / 变化 | 增量——只解析变化项，其余复用缓存 |
| 缓存里有当前不存在的证书 | 从缓存中移除 |
| 差异数 > `max(20, 总数/4)` | 全量重建 |

用 `hash + size` 而不是只用 hash 作为指纹：证书文件名是 `subject_hash_old`，由 subject 决定；如果某张证书的 subject 不变但内容变了，文件名不会变——`size` 能发现这种情况。

并发用原子 `mkdir` 锁，因为 toybox 的 `flock` 无法操作这个 shell 的 fd，而 Android `su -c` 下的 fork 级 PID 检测也不可靠。超过五分钟的陈旧锁会自动清除。

`DONE=0` 时 UI 每秒轮询一次 `syslist`；缓存已完整时显示 `n/n · 缓存命中`，完全不轮询。

## 用法

```sh
# 1) 放入证书——文件名随意，PEM / DER / bundle 都行
adb push myca.pem /data/local/cacerts/

# 2) 重启——post-fs-data 只在开机时运行
adb reboot

# 3) 验证
adb shell 'su -c "sh /data/adb/modules/ca-cert-merger/cli.sh users"'
adb shell 'su -c "sh /data/adb/modules/ca-cert-merger/cli.sh status"'
```

删掉文件再重启，证书就不再生效。

### 不重启也能启停

`cli.sh toggle <hash>` 加 `cli.sh apply` 可以立即生效，对已经在运行的 app 也有效——bind 会重新注入到每个 zygote namespace。

```sh
adb shell 'su -c "sh /data/adb/modules/ca-cert-merger/cli.sh toggle 5576d236"'
adb shell 'su -c "sh /data/adb/modules/ca-cert-merger/cli.sh apply"'
```

## 行为约定

| 情况 | 行为 |
|---|---|
| `/data/local/cacerts` 不存在 | 首次开机自动创建（`shell:shell 0775`，`shell_data_file`） |
| 目录为空 | **完全跳过**——系统 CA 库不受任何影响 |
| 有证书 | 合并并 bind，日志记录 `Merged N certs into ...` |
| 合并后总数 ≤ 10 | **拒绝生效**——安全阀，丢弃 tmpfs，证书库保持原样 |
| 手动重跑 | 先摘掉自己上次的 tmpfs 层，不会叠加 |
| 子目录 / 空文件 | 忽略（`-maxdepth 1 -type f -size +0c`） |
| 同一张证书出现在多个文件 | 按 hash 去重，只合并一次 |
| 解析成功的证书 | 无论原文件名是什么，都写成 `<hash>.0` |
| 无法解析的文件 | 在 WebUI 里标记为「无法解析」，合并时跳过 |
| 被关闭的证书 | 不参与合并，即使系统库里本来就有 |
| `.disabled` 等点开头文件 | 不作为证书来源 |

**安全阀**：真实 ROM 自带 100 多张 CA。如果合并结果少于 10 张，说明拷贝大面积失败（比如 APEX 还没挂好）。此时 bind 上去等于清空信任库、导致全系统 HTTPS 崩溃，所以宁可放弃生效。

**只摘自己的挂载**：`is_our_tmpfs()` 会查 `/proc/self/mountinfo`，确认该路径上挂的文件系统类型是 `tmpfs` 才执行 `umount`，ROM 自带的真实挂载绝不会被误摘。

## 日志与排障

日志固定写在 `/data/local/tmp/ca-cert-merger.log`，完整 `set -x` 跟踪，**每次开机覆盖**。

```sh
adb shell 'su -c "cat /data/local/tmp/ca-cert-merger.log"'

# 查看挂载（应有两条自挂记录）
adb shell 'su -c "grep cacerts /proc/self/mountinfo"'

# 确认 app 命名空间内可见
adb shell 'su -c "P=$(pidof com.android.chrome); nsenter --mount=/proc/$P/ns/mnt -- \
  ls /apex/com.android.conscrypt/cacerts | wc -l"'
```

| 现象 | 原因 | 处理 |
|---|---|---|
| 日志显示 `No certificate found` | 目录为空，或只有隐藏文件 | push 证书后重启 |
| `Cancelling ... due to safety` | 合并后 ≤ 10 张 | 检查证书是否真的拷进去了 |
| 证书在但 HTTPS 仍失败 | 文件名不是 `<hash>.0` | 见上面的证书格式章节（本模块会自动改名） |
| 装完没反应 | 没重启 | `adb reboot` |
| 两个 CA 模块打架 | 抢同一个 bind 点 | 同时只能启用一个 CA 模块 |

## 卸载

```sh
adb shell 'su -c "/data/adb/ksud module uninstall ca-cert-merger"'
adb reboot
adb shell 'su -c "rm -rf /data/local/cacerts"'
```

所有改动都是 tmpfs bind，没有修改任何分区，无需恢复。

## 验证记录

Redmi K80（`zorn`）/ Android 16 / KernelSU 32680，2026-11-28：

| 检查项 | 结果 |
|---|---|
| 149 张系统证书 + 2 张自定义 | 两个库都是 151 张 |
| 与 `openssl -subject_hash_old` 对照 | 150/150 系统证书 hash 一致，0 误判 |
| PEM / DER / bundle / 任意文件名 | 全部解析，写成 `<hash>.0` |
| 关闭 → 重新合并 | 证书即时移除，152 → 151，无需重启 |
| 打开 → 重新合并 | 证书即时恢复，151 → 152 |
| 关闭系统证书 | 从合并结果中排除 |
| 挂载类型 / 权限 | `tmpfs`，`0755 root:root`（不是 tmpfs 默认的 1777） |
| SELinux 标签 | 从目标目录继承 `system_security_cacerts_file` |
| app 命名空间内可见 | 是，新启动进程中的数量一致 |
| 原有系统证书 | 抽查全部保留 |
| 临时目录 / 挂载 | 完全清理 |
| 合并后 HTTPS | `curl https://www.baidu.com` → 200 |
| 索引生成（`find -printf`） | 150 张 0.07 秒（逐文件 `stat` 要 6.73 秒） |
| 缓存命中 | `already done` 0.32 秒，无后台任务 |
| 增量（缓存少一张） | 只补解析那张，恢复 150/150 |
| 陈旧条目（证书已不存在） | 下次 warm 时清除 |
| `size` 指纹变化 | 走增量路径重新解析该张 |
| `index.tsv` 损坏 / 版本不符 | 触发全量重建，150/150 DONE=1 |
| 并发 warm | 第二次返回 `already running` |
| 陈旧锁（>300 秒） | 自动清除，缓存命中继续 |
| UI 缓存命中 | 显示 `n/n · 缓存命中`，0 次轮询 |
| WebUI 导入 | md5 一致，立即解析为 `Import Test CA` |
| WebUI 删除 | 文件移除、触发重新合并、行消失；注入式文件名被拒绝 |
| CLI 软重启 | `ksud soft-reboot` 重跑 `post-fs-data`，设备恢复后 `boot_completed=1` |
| 重启弹窗 | 导入/删除/切换后均出现，软重启/完整重启/稍后三个分支都正确 |
