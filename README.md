# Agent 工作区

`agent-root` 是集成多产品与辅助仓库的根工作区。根 [pom.xml](pom.xml) 聚合了以下三个 Maven 模块：

| 模块 | 职责 |
| --- | --- |
| [Agent](agent/) | React 对话前端与 Spring AI Agent 服务端（`runtime-impl`），提供对话执行、技能、工具调用与多账号管理。 |
| [Metric Platform](metric-platform/) | 受治理的数据源、数据集、字段、维度、指标、关系、语义 SQL 编译、指标查询，以及指标管理控制台，详见[产品 README](metric-platform/README.md)。 |
| [spring-ai-alibaba](spring-ai-alibaba/) | `spring-ai-alibaba` 源码子模块。 |

除上述模块外，[.gitmodules](.gitmodules) 还包含以下 Git 子模块，各子模块均拥有独立的构建与发布生命周期（根 POM 不得成为任一产品的父 POM）：

| 子模块 | 用途 |
| --- | --- |
| [dbt-metricflow-service](dbt-metricflow-service/) | 基于 dbt / MetricFlow 的指标构建、部署、目录与查询执行服务（`dbt-service`）。 |
| [metric_store](metric_store/) | 指标平台使用的 Git 指标仓库。 |
| [Datus-agent](Datus-agent/) | Datus-agent 参考源码。 |
| [auto-ontology](auto-ontology/) | NVIDIA auto-ontology 参考源码。 |

## 工作区结构

| 路径 | 用途 |
| --- | --- |
| `agent/` | Agent 产品仓库（`data-agent-v3` `runtime-impl` 分支），包含 `backend/`、`frontend/` 与 `skills/`。 |
| `metric-platform/` | Metric Platform 产品仓库及其对外发布的 OpenAPI 契约（`api/openapi.yaml`）。 |
| `dbt-metricflow-service/` | dbt / MetricFlow 执行服务。 |
| `metric_store/` | 指标构建仓库。 |
| `spring-ai-alibaba/`、`Datus-agent/`、`auto-ontology/` | 关联源码与参考子模块。 |
| `.run/` | IntelliJ IDEA / PyCharm 共用启动配置（部分含历史配置）。 |
| `infra/compose/` | 本地基础设施及容器编排配置。 |
| `infra/docker/` | 共用镜像定义和 Nginx 反向代理配置。 |
| `infra/local-control/` | 本地服务桌面中控（统一启停 `dbt-service`、`metric-platform` 与 `agent` 前后端）。 |
| `infra/git/` | 本地 Gitea Git 服务初始化与测试脚本。 |
| `infra/swarm/` | Docker Swarm 打包和部署资源。 |
| `infra/verification/` | dbt-service 与指标平台契约及分支流程验证脚本。 |
| `infra/feishu-codex-bridge/` | 飞书 Codex 桥接工具。 |
| `infra/data-agent/` | 历史 Data Agent 迁移与数据库固件。 |
| `docs/` | 跨产品设计与规范文档（当前包含 `docs/superpowers/`）。 |

## 环境要求

- 支持子模块的 Git
- JDK 21 和 Maven（[metric-platform/pom.xml](metric-platform/pom.xml) 使用 Java 21，[agent/pom.xml](agent/pom.xml) 声明 Java 17）
- Node.js 和 npm
- Python 3.11+（含 Tk，用于桌面中控）与 `uv`（用于 `dbt-metricflow-service`）
- Docker Desktop
- 运行 `agent` 对话时，需配置 OpenRouter API Key（`OPENROUTER_API_KEY`，见[后端配置文件](agent/backend/app/src/main/resources/application.properties)）

## 组件访问信息

下表中的账号和密码是仓库内置的**本地开发默认值**，仅用于本地联调，不适用于生产环境。

### 宿主机开发模式

| 组件 | 默认访问地址 | 默认账号 / 密码 | 补充说明 |
| --- | --- | --- | --- |
| Agent 后端 | `http://127.0.0.1:8080` | — | 启动类为 `RuntimeImplApplication`，默认连接本机 PostgreSQL（`runtime_impl` 库）和 OpenRouter（`deepseek/deepseek-v4.1-flash-1017`）。 |
| Agent 前端 | `http://127.0.0.1:5173` | — | [vite.config.ts](agent/frontend/vite.config.ts) 固定端口 `5173`（`strictPort: true`），将 `/api` 代理到 `http://127.0.0.1:8080`。 |
| Metric Platform 后端 | `http://localhost:8090` | `admin` / `admin` | 启动类为 `MetricPlatformApplication`，连接本机 PostgreSQL（`metric_platform` 库）和 Redis。 |
| Metric Platform 前端 | `http://localhost:5173`（独立启动）或 `http://127.0.0.1:5174`（桌面中控） | `admin` / `admin` | [vite.config.ts](metric-platform/frontend/vite.config.ts) 将 `/api` 代理到 `http://localhost:8090`；桌面中控默认分配 `5174` 避免与 Agent 前端冲突。 |
| dbt-service | `http://127.0.0.1:8000` | — | 由 `dbt-metricflow-service` 启动，健康检查 `/health/ready`，文档 `/docs`。 |

### 共享基础设施（Docker Compose）

[infra/compose/compose.yml](infra/compose/compose.yml) 默认启动本地开发依赖，可通过 `infra/compose/.env`（参考 `infra/compose/.env.example`）覆盖默认值：

| 组件 | 宿主机访问地址 | 容器内访问地址 | 默认账号 | 默认密码 | 说明 |
| --- | --- | --- | --- | --- | --- |
| PostgreSQL | `localhost:5432` | `postgres:5432` | `data_agent` | `data_agent_local_dev` | 自动初始化 `data_agent`、`data_agent_v2`、`data_agent_v3`、`metric_platform` 库；`agent` 默认使用 `runtime_impl` 库（需按需建库或覆盖 `CHAT_DB_*`）。 |
| Redis | `localhost:6379` | `redis:6379` | `default` | `redis_local_dev` | 保存 Agent 登录会话（`agent:session` 前缀）、Metric Platform 身份令牌状态与集群事件。 |
| StarRocks | `127.0.0.1:8030` / `8040` / `9030` | `starrocks:8030` / `8040` / `9030` | `root` | 无 | 复用现有外部数据卷，仅本机可访问。 |
| Gitea | `http://127.0.0.1:3000`（Web） / `127.0.0.1:2222`（SSH） | `git:3000` / `2222` | `agent-admin`（Web） / `git`（SSH） | `1231`（Web 首次创建） | 启动时跳过已有账号。SSH 使用密钥，数据保存在外部卷 `agent-platform_gitea-data`。 |

> **注意**：[infra/compose/compose.yml](infra/compose/compose.yml) 中的 `--profile full` 目前仍引用历史 `data-agent-v2`（`data_agent_v2` 库与 `ollama`），尚未迁移至 `agent/`。如需容器化部署 `metric-platform` 与 `dbt-service`，请参考 [Compose 部署指南](infra/compose/README.md)。

连接 Compose PostgreSQL 示例：

```bash
PGPASSWORD=data_agent_local_dev psql -h localhost -p 5432 -U data_agent -d metric_platform
```

## 快速开始

### 1. 桌面中控统一管理（推荐）

需要在本地桌面统一管理 `dbt-service`、`Metric Platform` 与 `Agent` 的前后端时：

```powershell
# Windows PowerShell
.\infra\local-control\Start-LocalControl.ps1
```

```bash
# macOS / Linux / Git Bash
bash ./infra/local-control/start.sh
```

客户端支持启停、健康检测、日志和源码变更提示；点击前端端口可直接打开浏览器。详见 [本地服务桌面中控](infra/local-control/README.md)。

### 2. 克隆与初始化子模块

```bash
git clone --recurse-submodules https://github.com/823338779/agent-root.git
cd agent-root
```

对于已有的工作区：

```bash
git submodule update --init --recursive
```

### 3. 启动共享基础设施

在已有外部网络和数据卷的环境中，启动 PostgreSQL、Redis、StarRocks 和 Gitea。Gitea 启动时自动创建缺失的管理员账号。

```powershell
docker compose -f .\infra\compose\compose.yml up -d
```

首次准备 Gitea 外部卷或需要额外创建 `metrics` 私有仓库和本机 SSH 身份时，见 [Gitea 部署说明](infra/git/README.md)。

> 若使用 `agent` 默认数据库配置（`runtime_impl`），请先创建对应库与账号，或在 `agent/.env` 中覆盖 `CHAT_DB_URL`、`CHAT_DB_USER`、`CHAT_DB_PASSWORD`。

Agent 登录需要 Redis。在 `agent/.env` 中设置与 Compose 一致的 `REDIS_PASSWORD`，地址默认使用 `127.0.0.1:6379`，可通过 `REDIS_HOST` 和 `REDIS_PORT` 覆盖。配置示例见 [agent/.env.example](agent/.env.example)。

### 4. 构建与宿主机启动

分别快速打包两个产品后端（跳过测试）：

```bash
mvn -f agent/pom.xml -B -DskipTests package
mvn -f metric-platform/pom.xml -B -DskipTests package
```

在 IntelliJ IDEA 中打开根目录，可使用 [`.run/`](.run/) 中的配置启动 `MetricPlatformApplication`（端口 `8090`）与 `dbt-metricflow-service`（端口 `8000`）；`Agent` 可通过 `RuntimeImplApplication`（端口 `8080`）启动，参数统一在 [agent/backend/app/src/main/resources/application.properties](agent/backend/app/src/main/resources/application.properties) 或 `agent/.env` 中配置。

在不同终端中启动前端：

```bash
cd agent/frontend
npm ci
npm run dev
```

```bash
cd metric-platform/frontend
npm ci
npm run dev
```

## 验证

从工作区根目录执行完整后端验证：

```bash
sh ./agent/mvnw -f agent/pom.xml -B verify
mvn -f metric-platform/pom.xml -B verify
```

Docker 可用时，给 Agent 验证命令加上 `-Dsession.redis.tests=true`，用临时 PostgreSQL 和 Redis 容器验证重启后保持登录、退出后会话失效。

执行前端测试和生产构建：

```bash
npm --prefix agent/frontend test
npm --prefix agent/frontend run build
npm --prefix metric-platform/frontend test
npm --prefix metric-platform/frontend run build
```

开发时先执行受影响模块的最小测试，只在变更跨越模块或产品边界时扩大到上述完整验证。

## 在归属仓库中工作

产品代码必须放在拥有对应能力的子模块中。当 Agent 需要新的语义层能力时，应先在 Metric Platform 中实现并发布兼容 API，再更新 Agent 集成。

仅当任务需要固定新的子模块版本时，才先在归属子模块内提交产品变更，再更新根仓库中的 Git 链接。未经明确要求，不要自行创建提交。

根仓库默认隐藏子模块工作区的变更（`.gitmodules` 中配置了 `ignore = all`）。需要时请显式检查：

```bash
git status --ignore-submodules=none
git diff --ignore-submodules=none
```

## 基础设施和固件文档

- [本地服务桌面中控](infra/local-control/README.md)
- [Docker Compose 部署](infra/compose/README.md)
- [Gitea Git 服务部署](infra/git/README.md)
- [Docker Swarm 部署](infra/swarm/README.md)
- [指标构建协议与验证说明](infra/verification/README.md)
- [Data Agent 控制平面固件（历史）](infra/data-agent/postgres-control-plane-fixture/README.md)
- [Data Agent 旧会话迁移固件（历史）](infra/data-agent/postgres-session-migration-fixture/README.md)

执行任何重置、对账或破坏性迁移验证之前，请先阅读相关固件文档。

## dbt-service 与指标平台契约验证

从工作区根目录运行以下命令，校验服务端模型和指标平台的契约样例：

```powershell
# Windows
.\dbt-metricflow-service\.venv\Scripts\python.exe -B -X utf8 .\infra\verification\Test-DbtConsumerContracts.py
```

```bash
# macOS / Linux（使用 uv 或项目虚拟环境）
uv run --project dbt-metricflow-service python -B -X utf8 infra/verification/Test-DbtConsumerContracts.py
```
