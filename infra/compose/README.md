# Docker Compose 部署

根仓库 Compose 默认管理本地 PostgreSQL、Redis、StarRocks 和 Gitea。MinIO 和 Neo4j 使用独立的 [local-middleware 项目](#macos-上的-minio-和-neo4j)。`full` 仍引用历史目录 `data-agent-v2`，当前 `agent/` 的前后端由[桌面中控](../local-control/README.md)启动。

默认服务在 Docker Desktop 中显示于 `data-agent` 分组，Gitea 的 Compose 服务名为 `git`，容器名为 `gitea`。

## Gitea 管理员

单独启动 `docker compose -f infra/compose/compose.yml up -d --wait git` 和启动整套服务时，Gitea 都会在开放 Web 之前检查账号。默认用 `agent-admin` 和 `1231` 创建本地管理员。已有同名账号时，密码、权限和其他账号信息保持不变。

首次创建前可在 `infra/compose/.env` 中覆盖 `GITEA_ADMIN_USERNAME` 和 `GITEA_ADMIN_PASSWORD`。改动密码配置不会重置已有账号的密码。该默认密码仅供本地开发。首次使用的外部网络和卷见 [Gitea 部署说明](../git/README.md)。

## macOS 上重启已初始化的 Agent 环境

从工作区根目录执行。第一条命令只启动共享基础设施，第二条启动 Agent 知识库使用的 Elasticsearch。

```bash
docker compose -f infra/compose/compose.yml up -d --wait postgres redis starrocks git
docker compose -f agent/deploy/local-elasticsearch/docker-compose.elasticsearch.yml up -d --wait
./infra/local-control/start.sh --start-all
```

这套启动方式使用已有外部网络和数据卷。Agent 将账号和对话历史保存在 PostgreSQL 的 `runtime_impl` 库中。请保留本机 `agent/.env`，其中的数据库凭据和加密密钥用于访问已有数据源配置。所有宿主机端口仅绑定到回环地址。

Agent 的登录会话保存在共享 Redis 的 `agent:session` 命名空间中。请在 `agent/.env` 设置与 Compose 相同的 `REDIS_PASSWORD`，默认地址为 `127.0.0.1:6379`。从内存会话首次切换到 Redis 后需要重新登录一次。此后重启 Agent 可继续使用原登录会话，空闲 30 分钟后过期。

如需在本机公开某个 Gitea 仓库，在 `infra/compose/.env` 设置 `GITEA_FORCE_PRIVATE=false` 并重建 `git` 容器。新仓库仍默认私有，需单独将目标仓库设为公开。Agent 账号设置中填入 `owner/repo` 即可匿名读取，写入需要有权限的 Gitea 令牌。

## macOS 上的 MinIO 和 Neo4j

在已初始化的 Mac 上，从仓库根目录运行以下命令。显式指定两个服务即可启用对应的 profile。保留 `-p local-middleware`，让 Compose 识别已有容器和网络，避免在 `data-agent` 下重复创建。

```bash
docker compose -p local-middleware \
  --env-file "$HOME/Library/Application Support/DockerLANShare/middleware/.env" \
  -f infra/compose/compose.yml up -d --wait minio neo4j
```

| 服务 | 本机端口 | 账号 | 私有环境文件中的密码变量 |
| --- | --- | --- | --- |
| MinIO | S3 API `9000`，控制台 `9001` | `minioadmin` | `MINIO_ROOT_PASSWORD` |
| Neo4j | Browser `7474`，Bolt `7687` 和 `17687` | `neo4j` | `NEO4J_PASSWORD` |

端口绑定在 `127.0.0.1`，局域网访问由 Mac 上的共享脚本转发。容器间使用 `minio:9000` 和 `neo4j:7687`。MinIO 使用本机从源码构建的 `local/minio:RELEASE.2025-10-15T17-29-55Z` 镜像，包含健康检查程序 `/usr/bin/health`。

此配置复用外部网络 `local-middleware_default` 和三个外部卷 `local-middleware_minio-data`、`local-middleware_neo4j-data`、`local-middleware_neo4j-logs`。在另一台机器上运行前，需先准备镜像、密码文件、网络和数据卷。

## Windows 上初始化私有仓库和基础设施

若需要额外创建 `agent-admin/metrics` 私有仓库和本机 SSH 身份，使用以下命令。脚本会提示输入 `agent-admin` 的当前密码。

```powershell
.\infra\git\Initialize-GitService.ps1
docker compose -f .\infra\compose\compose.yml up -d
```

这会启动 PostgreSQL，创建 `data_agent`、`data_agent_v2`、`metric_platform` 数据库，并启动 Redis 和 Gitea。初始化脚本会交互读取密码且可重复运行；详细的 Agent 连接和数据持久化说明见 [Gitea Git 服务部署](../git/README.md)。

## 完整本地栈

Data Agent 复用同一 PostgreSQL 实例。已有数据卷可单独运行 `docker compose -f infra/compose/compose.yml run --rm data-agent-db-init` 创建 `data_agent_v3` 库，重复运行会保留历史。

可将 `infra/compose/.env.example` 复制为 `infra/compose/.env` 并调整本地值，然后构建和启动服务：

```powershell
docker compose --env-file .\infra\compose\.env `
  -f .\infra\compose\compose.yml `
  --profile full up -d --build
```

未指定 `.env` 时使用 Compose 中声明的开发默认值。

| 端点 | 服务 |
| --- | --- |
| `http://localhost:8080` | Data Agent web application and `/api` proxy |
| `http://localhost:8090` | Metric Platform web application and `/api` proxy |
| `localhost:5432` | Shared PostgreSQL |
| `localhost:6379` | Shared Redis |
| `http://127.0.0.1:3000` | Gitea Web 管理界面 |
| `127.0.0.1:2222` | Gitea SSH，仓库 `agent-admin/metrics` |

容器化旧版 Data Agent 默认通过 `host.docker.internal:11434` 访问 Ollama，可用 `OLLAMA_BASE_URL` 覆盖。

停止服务并保留数据：

```powershell
docker compose -f .\infra\compose\compose.yml --profile full down
```

只有明确要删除 PostgreSQL、Redis 数据时，才追加 `--volumes`。Gitea 的 SQLite、仓库及 SSH 主机密钥使用外部卷 `agent-platform_gitea-data`，该命令不会删除它们；旧 Git 卷也不会被自动迁移或删除。

## 本地指标平台和三个 dbt-service 副本

在运行下面的命令前，将同一部署凭据通过环境变量或 Compose 环境文件提供给 `DBT_SERVICE_TOKEN`。指标平台 API 使用它向所有执行服务副本发送带构建权限的指标查询。

在 Windows Docker Desktop 上，叠加 `metric-dbt.local.yml` 可在 `data-agent` 分组中运行指标平台（API、Web）、Neo4j 和三个 dbt-service。该配置复用已运行的 PostgreSQL、Redis、StarRocks，以及 `dbt-metricflow-service/config/service.yaml` 指向的已初始化服务库。Neo4j 使用原有的 `metric-platform_metric-platform-neo4j` 数据卷和 `metric-platform_default` 网络。共享基础设施若使用自定义 Compose 环境文件，请同时传入原文件。

在根目录执行：

```powershell
$stack = @('--env-file', "$HOME/.metric-platform/ontology.properties", '-f', 'infra/compose/compose.yml', '-f', 'infra/compose/metric-dbt.local.yml')
$services = @('dbt-service', 'metric-platform-api', 'metric-platform-web')
docker compose @stack build @services
docker compose @stack up -d --no-deps --wait neo4j
docker compose @stack up -d --no-deps --wait @services
docker compose @stack ps @services
```

控制台地址为 `http://127.0.0.1:8090`。宿主机通过 `http://127.0.0.1:8000` 访问 dbt-service，平台 API 通过同一 Nginx 在容器网络内的入口访问三个副本。每个副本使用独立临时目录，共享构建记录和产物。停止这组应用可执行 `docker compose @stack stop @services`。

发布指标查询权限版本时，先暂停指标 QUERY 流量，再同时更新平台和全部 dbt-service 副本。恢复流量前用同一受管指标核对两个账号的聚合值，并逐个副本验证缺少上下文的请求被拒绝。任一副本校验失败时继续暂停指标查询。回滚需配套恢复两端版本；旧版本缺少行列权限检查时，受管指标保持关闭。

## 指标开发分支

默认 Compose 为新分支流程提供基础设施。dbt-service 可按上节在容器运行，也可按产品 README 在宿主机运行。

Gitea 事件目标使用 `host.docker.internal:<服务端口>/internal/git-branch-events`；启用事件补偿扫描并停用旧平台发布者。
