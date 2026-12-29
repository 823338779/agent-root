# Gitea Git 服务

根仓库 Compose 使用固定镜像 `docker.gitea.com/gitea:28.4.0-rootless` 提供带 Web 管理界面的 Git 服务。Web 只监听 `http://127.0.0.1:3000`，SSH 默认只监听 `127.0.0.1:2222`，不会向局域网或公网开放。

服务使用 SQLite，配置、数据库、仓库和 SSH 主机密钥统一保存在外部卷 `agent-platform_gitea-data`。自助注册和安装页面已关闭。

## 启动 Gitea

在根目录执行。全新 Docker 环境需要先创建外部网络和卷，已有这些资源时直接运行最后一行。

```sh
docker network create data-agent_default
docker volume create agent-platform_gitea-data
docker compose -f infra/compose/compose.yml up -d --wait git
```

每次容器启动时，镜像先准备 `app.ini`，再执行 `gitea migrate` 和用户检查。若账号不存在，默认创建管理员 `agent-admin`，初始密码为 `1231`，仅供本机开发。可在首次创建前通过 `infra/compose/.env` 的 `GITEA_ADMIN_USERNAME` 和 `GITEA_ADMIN_PASSWORD` 覆盖默认值。已有同名账号会直接跳过，保留密码和权限。常规改密仍需至少 8 位。

Compose 启动不会创建仓库或修改本机 SSH 配置。已有仓库的可见性和分支规则保持不变。

## 可选的 metrics 仓库和 SSH 身份

需要 Docker Desktop、PowerShell 7、Git 和 OpenSSH。在根仓库执行：

```powershell
.\infra\git\Initialize-GitService.ps1
```

脚本固定使用 `agent-admin`，提示时输入该账号的当前密码。它执行以下操作。

1. 创建或复用外部卷，并只启动 Compose 的 `git` 服务（容器名为 `gitea`）。
2. 核对管理员，创建或核对私有仓库 `agent-admin/metrics`、客户端 SSH Key 和 `main` 保护规则。
3. 使用短期 API Token 完成配置，并在 `finally` 中撤销 Token。
4. 从本机 Docker 控制通道读取 SSH 主机公钥，严格维护专用 `known_hosts`。
5. 在 `~/.ssh/config` 中加入 `Include agent-metrics-git/config`，最后执行真实 `git ls-remote`。

初始化可以重复运行；同名资源与预期不一致时会停止，不会静默覆盖。改用其他 SSH 端口时执行：

```powershell
.\infra\git\Initialize-GitService.ps1 -Port 2223
```

后续 Compose 命令也必须使用相同的 `GIT_SSH_PORT`。如果已有 `known_hosts` 与当前端口或主机密钥不一致，脚本会停止，需人工核对后处理。

## 数据与升级

| 项目 | 存放位置 |
| --- | --- |
| SQLite、仓库、配置、附件和 SSH 主机密钥 | 外部卷 `agent-platform_gitea-data`，容器内 `/var/lib/gitea` |
| 客户端私钥、配置与主机信任 | 当前用户 `~/.ssh/agent-metrics-git/` |

`docker compose down --volumes` 不会删除这个外部卷。升级或迁移前应备份整个卷及客户端 SSH 目录。

旧自定义 Git 容器使用的两个外部卷不会被初始化脚本自动删除，也不会迁移到 Gitea；确认不再需要后可由运维单独清理。

## 验证与常用操作

在支持 `sh` 的终端运行 `sh infra/git/test-compose-admin.sh`，使用独立的 Compose 项目和临时卷验证首次登录、改密后重建和同名普通用户权限。

```powershell
# 使用随机容器、随机端口和随机卷，不向正式仓库写入测试提交。
.\infra\git\Test-GitService.ps1

docker compose -f .\infra\compose\compose.yml ps git
docker compose -f .\infra\compose\compose.yml logs --tail 50 git
docker compose -f .\infra\compose\compose.yml restart git
git ls-remote ssh://git@agent-metrics-git/agent-admin/metrics.git refs/heads/main
```

隔离测试覆盖 Web 健康、禁止注册、幂等初始化、SSH clone/push、`main` 强推与删除拒绝、功能分支以及容器重建后的数据和主机密钥持久性。测试日志中预期的 `push rejected` 是保护规则验收，不代表测试失败。

切换新协议时可显式追加 `-DisableLegacyPublishing`，停用已识别的旧自动发布 webhook，并保留无关通知。初始化不会安装新的发布 webhook。
