## 下载哪个文件

文件名中的 `amd64` / `x86_64` 指 Intel / AMD 64 位，`arm64` / `aarch64` 指 ARM 64 位（鲲鹏、飞腾等）；同一个包按架构各有一份。
安装与升级步骤见仓库 `docs/install-maintenance.md`。

### 交付客户：控制台（装在管理服务器上，任选一种）

| 文件 | 格式 | 适用 |
|---|---|---|
| `syedge-console_<版本>_amd64.deb` / `_arm64.deb` | deb 软件包 | Ubuntu、Debian、统信 UOS |
| `syedge-console-<版本>-1.x86_64.rpm` / `.aarch64.rpm` | rpm 软件包 | CentOS、RHEL、麒麟 V10、openEuler |
| `syedge-console-<版本>-linux-amd64.tar.gz` / `-linux-arm64.tar.gz` | 压缩包，解压即用 | 任意 Linux |
| `syedge-console-<版本>-windows-amd64.zip` / `-windows-arm64.zip` | 压缩包 | Windows |
| `syedge-console-<版本>-darwin-amd64.tar.gz` / `-darwin-arm64.tar.gz` | 压缩包 | macOS（演示、测试） |

控制台也可以直接用镜像 `ghcr.io/xiaoguan521/edgetraffic-os/console:<版本>`。

### 交付客户：节点镜像（Docker，不是 Release 里的文件，用 `docker pull` 下载）

镜像在 `ghcr.io/xiaoguan521/edgetraffic-os/` 下，同一个标签自动选择 amd64 / arm64。`<版本>` 如 `0.6.1`。

| 镜像 | 内容 | 适用 |
|---|---|---|
| `node` | 标准版数据面 + agent | 标准版，不用 Lua |
| `node-lua` | `node` + Lua 附加包（标准版模块） | 要用 Lua 的标准版 |
| `node-gm-lua` | 国密版数据面（铜锁）+ Lua 附加包 | 国密场景 |

`node-lua`、`node-gm-lua` 只在正式标签发布。

**只要独立数据面（不接控制台，配置自己维护）**

```bash
docker pull ghcr.io/xiaoguan521/edgetraffic-os/node:<版本>          # 标准版
docker pull ghcr.io/xiaoguan521/edgetraffic-os/node-lua:<版本>      # 标准版 + Lua
docker pull ghcr.io/xiaoguan521/edgetraffic-os/node-gm-lua:<版本>   # 国密版 + Lua
```

将 [独立部署示例](../deploy/docker-compose.standalone.example.yml) 保存为部署目录下的 `compose.yaml`。正式镜像的安装目录为 `/home/atwasoft/syedge`。
挂载 `./conf`、`./logs` 和 `./agent` 到安装目录下的同名目录。每台节点独用一个 `./agent` 卷，升级和重建时保留机器标识、注册凭据和批准记录。

首次启动需要可写的配置卷来生成基线。编辑 `./conf/current/` 后，执行 `docker compose exec syedge syedge -t` 校验，再执行 `docker compose exec syedge syedge -s reload` 或 `docker compose kill -s HUP syedge` 热加载。使用 PATH 中的 `syedge` 入口，以便自动准备日志和缓存目录。动态日志可用 `access_log logs/sites/$host.log;`，变量放在文件名里。若目录名中含变量，需另行创建对应目录并给工作进程写权限。

**容器运行身份**

独立版 Compose 模板显式使用 `SYEDGE_RUN_MODE=root-master`。运维人员可以直接用 root 启动、校验、重载并读取 `0600 root:root` 私钥。worker 仍以 `syedge` 运行，静态文件、Lua 和按请求写入的日志需要给这个用户相应权限。升级前请复核现有配置中的 `user` 指令。

- 自己维护的 Compose 文件若要沿用上述行为，在节点服务的 `environment` 中写入 `SYEDGE_RUN_MODE: root-master`。最初发布的 `0.6.1` 镜像默认使用 `root-master`。本次修订的通用镜像在未指定模式时使用 `nonroot`，避免旧托管节点升级时自动提权。目录准备、批准校验和只读挂载修复需要使用包含本次修改的镜像。
- `nonroot` 由 root 入口准备目录，master 与 worker 均以 `syedge` 运行。可写配置卷会调整属组及组读权限，只读配置卷需预先允许 `syedge` 读取配置与证书。
- `docker run --user syedge` 可用于独立运行。容器入口也以普通用户运行，跳过系统权限设置。使用自定义 UID 或挂载目录时，自行保证 `run`、`cache`、`logs`、`agent` 可写，配置可读，首次生成基线时 `conf` 也须可写。低端口需要容器环境允许该 UID 绑定。

**接入控制台**

在控制台“节点”页生成注册命令，在容器内执行。已有完整配置的只读卷可用于独立运行或观察接入。托管发布需要 `syedge-agent` 能写 `conf` 和 `conf/releases` 两级目录。Agent 意外退出时，入口会重试，数据面继续服务。

在 `root-master` 模式下，控制台下发的版本需匹配 `agent/approved.json` 中的摘要。原生兼容包还需要在提交时声明允许 root master 并由另一名管理员批准。缺少批准或校验不通过时请使用 `nonroot` 并重新走审批发布流程。手工维护的独立基线 `r000000` 可直接编辑和重载。

**Lua 独立模式**（`node-lua` / `node-gm-lua`；节点不能已接入控制台）：
`docker compose exec syedge bash /usr/local/share/syedge-lua/install.sh --standalone`，再 `docker compose exec syedge syedge -s reload`。
自己的 Lua 文件放宿主机 `./lualib/`（挂到 `<安装目录>/lualib`）。停用用 `--standalone-disable`。

### 交付客户：边缘节点首次安装（装在每台 syedge 服务器上，四种方式任选一种）

| 方式 | 文件 | 说明 |
|---|---|---|
| 软件包 | `syedge_<版本>_amd64.deb` + `syedge-agent_<版本>_amd64.deb`（arm64 同理） | deb 系统；`syedge` 是数据面，`syedge-agent` 是接入控制台的节点代理与 wrapper |
| 软件包 | `syedge-<版本>-1.x86_64.rpm` + `syedge-agent-<版本>-1.x86_64.rpm`（aarch64 同理） | rpm 系统 |
| 一键安装（root） | `syedge-node-<版本>-linux-amd64.tar.gz` / `-linux-arm64.tar.gz` | 解压后执行 `install.sh` |
| 整合包（推荐不接入控制台、或要国密 / Lua 的场景） | `syedge-all-<版本>-linux-amd64.tar.gz` / `-linux-arm64.tar.gz` | 节点包 + 国密版 + Lua 附加包，三者版本配套。`sudo ./install.sh` 装标准版 + Lua，`--gmssl` 装国密版 + Lua，`--no-lua` 不装 Lua，`--lua-standalone` 一步启用独立模式 Lua。只在正式标签发布；经控制台升级仍用下面的签名单包 |
| 免 root 安装 | `syedge-node-user-<版本>-linux-amd64.tar.gz` / `-linux-arm64.tar.gz` | 普通用户解压后执行 `install-user.sh`，装在用户目录，只能使用 1024 以上端口（见包内 README.txt） |

### 交付客户：经控制台统一升级 / 扩展（先在离线签名机上签名，再导入控制台“版本库”）

| 文件 | 内容 | 签名参数（`syedge-license-signer sign-package`） |
|---|---|---|
| `syedge-<数据面版本>-amd64.tar.gz` / `-arm64.tar.gz` | 标准版数据面升级包 | `-name syedge -variant standard` |
| `syedge-<数据面版本>-1-gmssl-amd64.tar.gz` / `-arm64.tar.gz` | 国密版数据面升级包（铜锁，国密 TLCP，见 `docs/gm.md`） | `-name syedge -variant gmssl` |
| `syedge-lua-<数据面版本>-x86_64.tar.gz` / `-aarch64.tar.gz` | Lua 附加包，标准版与国密版通用（见 `docs/lua.md`） | `-name syedge-lua -variant lua` |
| `syedge-agent-<版本>-amd64.tar.gz` / `-arm64.tar.gz` | agent 升级包 | `-name syedge-agent` |

签名时另加 `-version <包的版本>` 与 `-arch amd64|arm64`（文件名为 `x86_64` / `aarch64` 的也写 `amd64` / `arm64`）。
数据面版本跟随上游源码（如 `1.30.6`），与产品版本 `<版本>` 无关。国密包的发行版本如 `1.30.6-1`，签名参数 `-version` 必须完整包含 `-1`；已装 Lua 的节点还需导入相同发行版本的 Lua 附加包。

### 只给厂商内部，不要发给客户

| 文件 | 内容 | 放在哪 |
|---|---|---|
| `syedge-vendor-tools-<版本>-<系统>-<架构>` | 离线签名工具 `syedge-license-signer` 与运维手册 | 离线签名机（`docs/license-ops.md`） |
| `syedge-license-portal-<版本>-linux-amd64.tar.gz` / `-arm64.tar.gz` | 授权后台（客户、订单、审批、签发记录），只持有公钥 | 厂商内网服务器 |

`SHA256SUMS` 是全部文件的校验和（`sha256sum -c SHA256SUMS --ignore-missing`），可以与客户文件一起提供。
