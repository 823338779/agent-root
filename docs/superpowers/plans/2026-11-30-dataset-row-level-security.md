# 指标查询中的数据集行权限与列权限实施计划

> **执行说明**　任务步骤记录实施前的预期，实际验证结果见文末。单会话执行使用 `superpowers:executing-plans`，分任务委派使用 `superpowers:subagent-driven-development`。执行者先阅读[设计稿](../specs/2026-11-30-dataset-row-level-security-design.md)。

**目标**　控制台和 MCP 发起 `mode=QUERY` 指标查询时，按当前账号的列许可与行范围返回聚合结果。禁止列出现在业务 SQL 的任何位置都拒绝整条请求，允许的聚合在读取底表时先限定行。

**架构**　指标平台管理当前策略、身份与固定构建成员，向 dbt-service 发出经认证的结构化请求。dbt-service 用该构建的 Manifest 和字段证据解释物理读取，在请求专属的 MetricFlow SQL Client 内校验并改写最终语句。策略接入 `engine.query()` 交付最终 SQL 的执行边界。指标请求中的维度分组、绑定维度、筛选与排序都属于本期范围。

**技术栈**　Java 21、Spring、MyBatis、Flyway、PostgreSQL、React、FastAPI、Pydantic、dbt、MetricFlow、SQLGlot、StarRocks。

## 代码基线与实施边界

| 范围 | 已核对的实现 | 计划使用的位置 |
| --- | --- | --- |
| 平台 develop `484403d` | `QueryService.submit` 取当前 principal，`MetricMcpTools` 也调用此方法。普通账号取数由 `AssetAccessService.check` 检查实时构建 | 仅在指标 QUERY 分支构造内部上下文，管理者查询同样执行策略 |
| 资产与字段 | V21/V23 已有 `(tenant_id,asset_id)`、构建登记完成标记和成员 `node_id`。`OntologyBindingService.columns` 会要求当前部署，`StarRocksColumnReader` 能报告物理列、类型和清单完整性 | 复用稳定资产及物理列读取能力。历史构建另取固定版本证据，不能用当前本体列页面的结果证明历史结构 |
| dbt-service develop `135ce05` | `api/queries.py → application/queries.py → execution/query.py`。`MetricFlowClient._engine` 使用 `_sql_client`，绑定维度分支也到达同一 client。指标查询解析维度时可通过规划引擎内部验证时间粒度 | 在指标取数的 SQL Client 检查最终 SQL。公开 EXPLAIN、PREVIEW、DIMENSION_VALUES 均在本期范围之外 |
| SQL 与部署 | `StarRocksSqlClient` 继承上游 `AdapterBackedSqlClient.query`，该方法记录 stmt、拒绝非空绑定、调用 adapter 并转换表格。平台 `HttpBuildGateway.call` 已读取 `DBT_SERVICE_TOKEN` 发送 Bearer，根 Compose 起三个执行服务副本 | 复用认证头；Python 端验证。沿用现有渲染器和结果协议；在真实 Python 3.12 镜像验证 lock 中的 SQLGlot 30.18.0 |

工作区根固定的平台版本是 `95938cc`。在上述两个现有 develop 目录执行，不切 worktree。根仓库只承担共享部署与跨产品验收。每个产品独立构建，提交按仓库显式列出本任务文件，先检查已暂存的其他工作。完成实施计划后按仓库分别提交；更新根 gitlink 另由工作区采用版本时决定。

### 需要评审的产品选择

**列规则主体。** 本计划采用租户内具体账号的字段拒绝清单。未配置的字段继承数据集许可，管理者作为查询账号同样可被限制。配置在数据集详情选择账号与字段。若决定按角色或用户组授权，需要先调整任务 2、3 的表键和界面。

### 全局约束与复核重点

- 行条件第一版只有部门、门店两个集合成员判断；多个条件 AND，空集合产生恒假谓词。列校验先于行改写。只检查 SQL 直接读取的物理关系，单独查询已发布下游时由下游规则决定。
- 平台公开请求只含查询参数。内部策略没有 SQL 片段；缺失策略与明确空集合有不同结果。规则和账号属性每次重新读取；构建、凭据、规则、字段、关系或方言任一必要证据不完整均在业务 SQL 执行前失败。
- 保留项目注释、常量、迁移字段注释及中文文档约定。依赖沿用本地锁，不引入 Datus SQL Policy。测试使用合成订单、账号和令牌。
- 复核五处最容易误放行的输入：历史构建字段变更（任务 1、4），CTE 遮蔽同名物理表（任务 5），外连接右侧重复读表（任务 6），仅在窗口排序出现禁列（任务 5），仅在绑定维度分组时引用禁列（任务 6）。

下文 Java 类名按产品模块的 `src/main/java/com/metricplatform/` 包路径定位，测试使用对应 `src/test/java/`。Python 模块路径相对 `dbt-metricflow-service/src/dbt_metricflow_service/`。Java 定向验证在 `metric-platform/` 运行，命令中的 `TESTS` 替换为任务指定的逗号分隔类名：

```powershell
mvn -f backend/pom.xml -B -pl metric-app -am '-Dtest=TESTS' '-Dsurefire.failIfNoSpecifiedTests=false' test
```

## 任务 1　建立构建到物理关系和字段的可验证映射

**归属**　dbt-service 的 `execution/build.py`、`platform/manifest_capture.py`、`application/catalog.py`、`models/catalog.py`、`engines/dbt.py`；新增 `platform/policy_catalog.py` 和 `tests/test_policy_catalog.py`。构建时通过 `ManifestCapture.persist` 现有的 `memory_files` 一起封存字段清单。平台沿用 `metric-core/catalog/AssetGrantRepository.java` 的成员标识和 `BuildGateway.resource(UUID buildId, String resourceId)` 的固定版本详情入口。

- 先写 `test_historical_build_uses_its_own_column_inventory`。对同一数据集准备 B1/B2，物理别名、门店类型分别不同，断言按 build/node 取得各自关系及字段。增加缺 schema、重复映射、ephemeral、声明列不全和历史产物缺失用例。运行 `uv run --frozen pytest -q tests/test_policy_catalog.py` 确认红灯。
- 定义 `PolicyCatalog.for_build(manifest, inventory, execution_target)`，按节点输出物化类型、完整关系、带大小写语义的列名与物理类型、完整性。优先使用已有可证明完整的封存证据；声明型 Manifest 的 columns 不能证明完整。对 StarRocks 已发布 SQL 表/视图在构建成功时采集缺少的物理清单，与 Manifest 一起绑定同一 output_set_id。经固定构建的受信资源详情向平台提供同一清单；同步补充其响应模型与契约测试。发布成功但元数据不可见时标识不可用，禁止由空清单推断无限制。
- 公共字段键采用稳定 assetId 加精确物理列名，保存时记录受支持的物理类型。列改名或类型不兼容时保留原规则并报告无法映射，管理员明确重配。清单与实际运行关系可能漂移时，在使用通配符前要求可信的一致性证据或使用已验证列显式展开；历史版本无法证明关系/字段一致时拒绝相关读取。
- 重跑上述测试及 `uv run --frozen pytest -q tests/test_manifest_capture.py tests/test_client_manifest_context.py`。确认旧构建的普通无规则查询仍可按原契约工作，旧构建遇到需要且缺少的字段证据时明确失败。

## 任务 2　实现账号属性与数据集策略管理

**归属**　平台 `metric-persistence/src/main/resources/db/migration/V27__dataset_query_policies.sql`（实施时核对下一迁移号）；新增 `metric-core/catalog/DatasetPolicyRepository.java`、`metric-persistence/persistence/store/DatasetPolicyStore.java`、同模块 mapper/XML；扩展 `metric-app/identity/api/TenantAccountController.java` 和 `identity/TenantAccountService.java`；新增 `metric-app/catalog/DatasetPolicyService.java`、`catalog/api/DatasetPolicyController.java`。契约在 `api/openapi.yaml`。

- 在 `TenantAccountApiTest`、新增 `catalog/DatasetPolicyApiTest` 编写并运行红灯测试。断言管理者可改自己及本租户读者，跨租户 ID 不可读写，读者写入返回 403；一项无效字段导致整个 PUT 回滚；重复保存结果相同；删除后重新读取为空；同名的另一环境资产不受影响。
- 以租户复合外键关联现有 platform_user 和 deployed_asset。按账号原子替换部门、门店 ID 列表（存文本以保留前导零）；行条件以稳定数据集为单位保存，列拒绝按数据集、字段、主体账号唯一。账号属性的空列表和规则删除各有明确语义。事务内全量替换同一策略，串行化同一资产的并发替换，审计记录操作者、目标和变更类型。
- 新增管理接口 `GET/PUT /api/v1/tenant/accounts/{userId}/attributes`（departmentIds、storeIds），`GET/PUT/DELETE /api/v1/assets/{assetId}/query-policy`（rowConditions、columnDenials）。PUT 携带展示时的 buildId，服务按租户、生效部署、成员、已发布 SQL 数据集及任务 1 字段证据校验，发布切换后旧表单拒绝保存。行条件形如 `{columnName,attribute}`，attribute 仅接受 DEPARTMENT_IDS、STORE_IDS；列拒绝形如 `{accountId,columnName}`。DELETE 清空该资产策略，允许移除已失效字段。OpenAPI 覆盖字段、错误、角色和原子替换语义。
- 运行定向 Maven 测试 `TenantAccountApiTest,DatasetPolicyApiTest`，用真实 PostgreSQL 迁移覆盖已有账号、旧资产、唯一键及租户复合外键。检查审计中不含用户录入的属性值。

## 任务 3　把配置接入账号页和数据集详情

**归属**　平台 `frontend/src/features/accounts/TenantAccountsPage.tsx`、`frontend/src/features/dbt/DbtResourceDetail.tsx`、`frontend/src/api/authApi.ts`、`frontend/src/api/buildCatalogApi.ts` 及相邻测试。

- 在两个页面的现有测试写用户操作：管理者修改 A 的门店为 101、102，保存并重开后回显；在订单数据集选择门店列、添加部门条件、拒绝 A 访问成本，保存并删除规则；读者没有编辑入口，字段读取失败或构建切换时不能覆盖原规则。断言发出的请求使用稳定 assetId、账号 ID 和当前 buildId。
- 在 `frontend/` 运行 `npm test -- src/features/accounts/TenantAccountsPage.test.tsx src/features/dbt/DbtResourceDetail.test.tsx`，确认因新操作缺失失败。账号页支持管理者自身；详情页若只有 nodeId，从该构建登记的资产定位唯一 assetId。字段选择使用任务 1 的字段清单，保存失败保留草稿，删除后重新读取。
- 实现任务 2 的类型化客户端与页面交互。重跑同一命令并执行 `npm run build`；验证浏览器提交的查询请求从未携带规则、属性或服务凭据。

## 任务 4　由平台生成可信上下文，dbt-service 验证后受理

**归属**　平台 `metric-app/query/QueryService.java`、新增 `catalog/DatasetPolicyResolver.java`、`metric-core/catalog/BuildContracts.java`、`BuildGateway.java`、`metric-engine/engine/dbt/runtime/HttpBuildGateway.java`。服务 `api/queries.py`、`models/queries.py`、`application/queries.py`、`execution/query.py`、`bootstrap.py`、`settings.py`。

- 先写两端失败测试。Java 用 `QueryControllerTest,MetricMcpQueryTest,HttpBuildGatewayTest,DeployedAssetAccessApiTest` 验证同一账号的控制台与代理产生同一策略、管理者也有限制、修改属性后下次请求更新、历史 B1 不取 B2 成员、公开请求伪造上下文被拒。Python 在 `tests/test_query_contracts.py` 断言无凭据/错凭据、缺任一集合、buildId 不符、重复目标和未知操作符均不进入 executor。
- 定义 `DatasetPolicyResolver.resolve(UUID buildId, PlatformPrincipal actor)`。在一个一致的读快照内，核对租户及构建已完整登记，批量读取该构建全部数据集成员（包括非显式选中和未单独授权的底表）、当前行条件、账号列拒绝和当前属性。以成员 nodeId 映射规则；对整数做有范围的精确转换，对字符保留原值；不支持的类型、溢出和映射冲突都返回策略错误。没有该构建成员的其他环境资产不参与。成员登记或策略加载失败不能返回空集合。
- 新增内部网关方法 `ResultPage queryMetrics(UUID buildId, QueryRequest request, DatasetPolicyContext policy)`，只接受 QUERY。`QueryService.submit` 按 mode 分派，原网关方法只接受其余模式。指标请求发送 `{query,policy:{buildId,rowRules,columnRules}}`。rowRules 条目携带 nodeId、列名、物理类型、固定 IN 操作和类型化值数组；columnRules 条目携带 nodeId 及该账号禁用列。两数组必填，可同时为 []；禁用字段在历史版本消失时也必须保留未能映射的错误。公开 DTO 保持独立，响应保留 buildId、mode 一致性校验。只向审计记录 build、账号、模式、结果码，拒绝也可归因。
- Python submit 在共享路由按请求形状及业务 mode 联合分派：嵌套请求只接受 QUERY，旧扁平请求只接受其他已支持模式。测试旧格式 QUERY、缺上下文的 QUERY 和内外模式矛盾均被拒绝。指标分支在加载构建前恒时校验 Bearer。逐层显式传递 policy 到 `QueryExecutor.execute_query`，绑定当前 StoredBuild 和本次 client，不写进单例。未接通策略引擎前拒绝所有有策略请求。验证两个并发账号无法交叉使用属性。
- 运行上述 Java 测试及 `uv run --frozen pytest -q tests/test_query_contracts.py tests/test_query_execution.py tests/test_api_contracts.py`。将指标查询测试桩接到 queryMetrics 并生成合法 envelope，复跑共享入口既有契约测试以验证模式分派。

## 任务 5　识别物理读取并校验原业务 SQL 的列来源

**归属**　服务 `pyproject.toml`、`uv.lock`；新增 `engines/sql_policy.py` 和 `tests/test_sql_policy.py`。输入为原生最终 SQL、任务 1 的构建目录、任务 4 的不可变策略。输出为已经检查的 AST 以及每一次物理表读取与目录项的对应关系。

- 写参数化测试 `test_denied_business_reference`：成本列仅出现在投影、聚合、过滤、JOIN ON、GROUP BY、HAVING、ORDER BY、窗口排序、别名、嵌套子查询、CTE 或星号展开中的任一处均得到 `COLUMN_ACCESS_DENIED`。同名 CTE、限定星号、COUNT(*)、列歧义、缺失三段名上下文各有正反例。运行 `uv run --frozen pytest -q tests/test_sql_policy.py` 确认失败。
- 将当前锁中的 SQLGlot 30.18.0 声明为直接锁定依赖，用 uv 更新锁并检查差分。实现 `analyze_business_sql(sql, catalog, policy) -> CheckedQuery`：按 adapter 实际类型决定方言；StarRocks 仅用 starrocks。限定完整消费的一条受支持只读查询；在分析副本内按 scope 逐层解析源、关联别名、投影及星号，名称补全只采用已验证 catalog/schema。逐个访问叶列，包括不出现在最终输出的表达式。保留原 AST 的结构供后续改写。
- 已证明缺少许可返回 403 和稳定错误码，语法不支持、表或列来源不唯一、清单不全不能证明权限时返回独立的安全错误。对于已经明确无任何策略的其他现有适配器，按既有方式执行指标 QUERY。有策略且没有对应方言实现时拒绝。
- 重跑本任务测试，用固定构建生成的真实 SQL 加入回归样本；仅用合成数据，保留真实别名结构和方言。确认分析过程不调用数据库适配器。

## 任务 6　在指标执行边界施加行条件并验证日志脱敏

**归属**　服务 `engines/sql_policy.py`、`engines/metricflow.py`、`adapters/starrocks.py`、`execution/query.py`、`api/errors.py`，扩展 `tests/test_sql_policy.py`、`tests/test_query_execution.py`。上游参考实现位于 `vendor/metricflow/dbt-metricflow/dbt_metricflow/cli/dbt_connectors/adapter_backed_client.py`。

- 红灯用例：同一订单表被读两次都受限；LEFT JOIN 的右侧无匹配仍保留左行；门店与部门同时满足才返回；空属性只使该表读取为空。门店列对账号禁用时仍可作为可信行条件，账号按门店筛选则整条失败。模拟解析失败、生成失败、漏改一次读取都断言业务适配器调用次数为零。
- 实现 `apply_row_rules(checked, policy) -> SecuredQuery`，在每处物理读取内部生成受控过滤关系，保留对外别名、列解析及外连接位置，不把策略专用列加入业务投影。按读取实例而非按表名验证注入覆盖，空列表使用恒假。严格按目标方言生成并复核；未知节点或覆盖不全即失败。多表分别取各自条件，遇到物化下游以该关系为终点。
- 在请求级 `StarRocksSqlClient.query` 接入先验列、再改写、后执行的顺序。保留 `engine.query()`、连接生命周期、返回列序、行类型及 limit+1 截断。检查协议的 execute、dry_run 等旁路：查询路径不能委托给未受检执行方法。在真实驱动验证绑定与结果转换；若现有接口不支持绑定，采用按已核实列类型构造的 AST 字面量，由 StarRocks 生成器序列化。测试前导零、引号、反斜杠、空值与数字边界。禁止字符串拼 SQL。
- 用 adapter spy 核对这些指标用例仅执行通过检查的最终 SQL，且每处受管读取都有对应谓词。注入可识别的合成值，捕获 MetricFlow、dbt events、driver、异常链、追踪、标准输出和 API 错误；成功、拒绝和数据库报错时均不得出现 SQL 或属性值。不要将带值 SQL 交给会记录 stmt 的父类方法。确认证据覆盖上游引擎在进入 client **之前**产生的日志。
- 运行 `uv run --frozen pytest -q tests/test_sql_policy.py tests/test_query_execution.py tests/test_bound_query_integration.py`；覆盖普通分组和绑定维度两种指标查询；断言仅由绑定维度引入的禁列也会使整个指标请求被拒。

## 任务 7　真实 StarRocks 与三副本部署验收

**归属**　服务新增 `tests/test_starrocks_dataset_policy_integration.py`，复用 `tests/test_bound_query_integration.py` 的真实 MetricFlow 生成方式。根仓库更新 `infra/compose/metric-dbt.local.yml` 和 `infra/compose/README.md`；平台更新查询错误映射和 `api/openapi.yaml` 的公开错误示例。

- 先写端到端断言并确认其在基线上失败。合成订单设门店 101、102、103 金额分别 10、20、40，部门相同；另发布只含日期和日金额的物化日报。固定同一构建，A 可见 101、102，B 可见 103。两人查询订单金额分别为 30、40，按已获许可的门店字段分组查询金额时，A 得到 101→10、102→20，B 得到 103→40；有日报资产使用权时单读无规则日报均为 70。去掉订单行规则后均为 70，恢复策略再改 A 属性为 103，下一请求应为 40。用另一组账号覆盖同一成本指标一方成功、一方整条拒绝。
- 通过控制台 HTTP 与 MCP 各执行一次；覆盖已授权历史构建使用当前策略、普通账号实时构建切换、管理者属性为空、仅在指标筛选中引用禁列时整条请求被拒。真实执行多指标、重复读取、同名 CTE、外连接、窗口、三段关系、含引号的字符 ID、已有限制条件；先与原生无限制结果比较，再比较预先计算的受限结果。先从引擎生成 SQL；引擎不会自然生成的形状用独立方言执行样例补足并标注来源。
- 平台和 dbt-service 三副本从部署环境注入同一 `DBT_SERVICE_TOKEN`。按根部署 README 的构建/启动命令在隔离环境联调，验证镜像内 SQLGlot 版本与方言可加载。对每个副本检查合法调用、错凭据/无上下文拒绝和日志脱敏。切换期间先摘除旧查询流量，匹配版本共同上线；验证失败维持受管查询关闭。回滚需恢复兼容的双端组合并继续阻止受管查询落入旧无策略路径。
- 在服务目录运行 `uv sync --frozen --all-groups`、`uv run --frozen pytest -q tests/test_starrocks_dataset_policy_integration.py -rs`、`uv run --frozen pytest -q`、`uv run --frozen ruff check src tests`。真实 StarRocks 测试须实际执行；环境未就绪或用例 skip 时记录缺口，不能签收方言验收。平台执行 `mvn -B verify`，前端运行 `npm test` 与 `npm run build`。
- 在两个产品仓库分别核对 status、暂存差异及本次验证结果，只提交计划对应的实现。建议提交说明为 `feat: 管理数据集策略并绑定查询账号`、`feat: 在 MetricFlow 执行边界落实数据集权限`。根目录以 `git status --ignore-submodules=none` 与 `git diff --ignore-submodules=none` 核对共享部署资产后提交 `chore: 配置数据集权限查询的服务间凭据`，避免纳入其他产品变更或生成的密钥。

## 实施与验收记录（2026-11-30）

- 平台将部门、门店属性及账号级列禁用规则保存在 PostgreSQL。管理控制台与 MCP 的指标查询都由平台绑定账号和构建。StarRocks 执行端使用构建封存的物理字段清单校验业务 SQL，在每处底表读取时应用行条件；历史数据类型无法核实时返回策略错误。
- 在隔离的 PostgreSQL 和真实 StarRocks 上，三个 Linux 执行服务副本均通过同一构建验收。每个副本都验证了缺失或错误凭据、缺失上下文、两组账号属性分别汇总出 30 和 40、成本列返回 403，以及容器日志不含业务 SQL 和测试属性。平台跨服务验收通过控制台 HTTP 查询得到 30，通过 MCP 客户端调用 `query_metrics` 得到 40；使用合成登录身份及部署指针，经过真实的策略存取、服务间 HTTP 网关和仓库执行。
- 执行服务全量 225 项通过，包含 7 项真实 StarRocks 测试。平台前端 203 项通过，生产构建成功。平台后端在当前源码的临时副本中完成打包，全量报告 302 项通过、2 项既有本体用例跳过。
- 修改涉及的 Java 和 Python 文件通过各自的格式或静态检查。直接运行全仓检查仍可见既有问题：平台 `HttpEnvironmentBuildGateway.java` 的 Spotless 格式差异，以及执行服务 `workers/build.py:137` 的 Ruff 行长。后端临时副本打包时跳过 Spotless，改动文件在工作区单独校验。
- 三副本使用本地已有的 Python 3.12 服务镜像加载本次源码；从头构建镜像的尝试在下载原有大型依赖时停止。Compose 配置校验通过。发布时在平台和三个执行副本配置相同的 `DBT_SERVICE_TOKEN`，按部署文档成组切换。
