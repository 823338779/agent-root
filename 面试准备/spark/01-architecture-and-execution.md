# 第 1 讲：Spark 核心架构、执行链路与平台部署模式

> 配合交互图食用：[01-architecture-visual.html](./01-architecture-visual.html)（本讲 3 组互动图解） · [spark-architecture.html](./spark-architecture.html)（全栈 SQL 执行图）
> 适用岗位：**数仓开发 / 数据平台开发**

---

## 一、核心角色与职责边界

一条 Spark SQL 在分布式集群中运行，本质上是**控制平面（规划与调度）**与**计算平面（分布式并发执行）**的协作：

| 角色 | 所在位置 | 核心职责 | 常见误区 / 面试点 |
| :--- | :--- | :--- | :--- |
| **Client / 网关** | 提交端 / Kyuubi | 提交作业、接收最终结果（JDBC/CLI/调度系统） | 客户端只负责提交与收结果，不直接读 HDFS 大表 |
| **Cluster Manager** | YARN RM / K8s API Server | 资源编排与容器分配，拉起 Driver 和 Executor 容器 | Spark 本身不管物理机资源池，只向 CM 申请容器 |
| **Driver** | 独立 JVM（SparkSession） | Catalyst 编译优化、DAGScheduler 切 Stage、TaskScheduler 派发 Task、维护状态与元数据、聚合 `collect` / Broadcast 数据 | **不处理海量明细**，但 `collect()` 过大、Broadcast 表过大、分区/小文件元数据过多都会把 Driver 打爆（Driver OOM） |
| **Executor** | Worker 节点 JVM | 真正执行 Task（多线程池，1 Core ≈ 1 并发 Task 槽位）、读写 HDFS/S3、管理内存缓存与本地 Shuffle 盘 | Executor 挂了可重试 Task；Driver 挂了整个 Application 直接失败 |
| **Catalog / Metastore** | Hive Metastore / Iceberg Catalog | 提供表 Schema、分区路径、统计信息（行数/文件大小，供 CBO 判断小表广播） | 统计信息过期会导致 CBO 误判（该广播没广播，或不该广播强行广播导致 OOM） |

---

## 二、作业执行四层粒度：Application → Job → Stage → Task

面试经常让“从提交一条 SQL 到出结果，讲清楚 Job / Stage / Task 是怎么划分的”：

```text
Application（一次 SparkSession / spark-submit 生命周期）
 └── Job（每触发一次 Action 算子，如 collect / count / write / show，生成一个 Job）
      └── Stage（DAGScheduler 从后往前回溯，每遇到一次宽依赖 Shuffle 切分一个 Stage）
           └── Task（Stage 内的最小调度单元；1 个分区 = 1 个 Task，发送到 Executor 线程执行）
```

### 1. 窄依赖 vs 宽依赖（Stage 切分的根本依据）
- **窄依赖（Narrow Dependency）**：父 RDD 的一个分区**最多被子 RDD 的一个分区**使用（如 `map`、`filter`、`flatMap`、`union`）。
  - **特点**：不需要跨节点搬运数据，多个窄依赖算子会被合并到**同一个 Stage** 里，在单个 Task 内以**内存流水线（Pipeline）**方式一条数据贯通跑完（配合 WholeStageCodeGen 甚至编译成一个 `for` 循环），零网络开销。
- **宽依赖（Wide Dependency / Shuffle Dependency）**：父 RDD 的一个分区会被子 RDD 的**多个分区**消费（如 `groupByKey`、`reduceByKey`、`join`（非 Broadcast）、`repartition`、`distinct`）。
  - **特点**：必须按 Key 重新哈希/排序分区，写本地磁盘（Shuffle Write），下游再跨网络拉取（Shuffle Fetch）。
  - **为什么要在这里切 Stage？** 因为下游 Task 必须等上游**所有 Task 都写完 Shuffle 文件**才能开始拉取，这天然形成了一道同步屏障（Barrier）。

### 2. Stage 的两种类型
- **ShuffleMapStage**：非最后一个 Stage，输出必须写 Shuffle 文件供下游消费。
- **ResultStage**：Job 的最后一个 Stage，直接产出最终结果（写表、写文件或返回给 Driver）。

### 3. 容错与血缘（Lineage）
- 窄依赖下某分区丢失：只需重算对应的那一个父分区，开销极小。
- 宽依赖下某分区丢失：若上游 Shuffle 文件已落盘且还在（尤其开启 ESS），直接重新拉取即可；若上游节点宕机导致 Shuffle 文件丢失，则需重算上游对应 Stage。

---

## 三、部署模式：Client vs Cluster（数仓 & 平台必考）

核心区别只有一句话：**Driver 进程运行在哪里？**

| 对比维度 | `deploy-mode = client` | `deploy-mode = cluster` |
| :--- | :--- | :--- |
| **Driver 位置** | 运行在**提交作业的本地机器**（宿主机/边缘机/网关机） | 由 Cluster Manager（YARN/K8s）在**集群内部随机节点**拉起 |
| **网络与稳定性** | 提交机与集群 Executor 之间高频通信，提交机断开/宕机则作业直接失败 | 提交后提交机即可退出，作业在集群内自治运行，更稳定 |
| **资源风险** | 大量任务在同一台调度机提交时，容易把调度机内存/网卡打爆 | Driver 资源纳入 YARN/K8s 统一配额与隔离管理 |
| **日志查看** | 终端实时打印 Driver 日志，方便本地调试 | 需通过 YARN UI / Spark History Server / K8s logs 查看 |
| **适用场景** | `spark-shell` / `spark-sql` 交互调试、开发测试 | **生产数仓离线调度（DolphinScheduler / Airflow 等）标配** |

---

## 四、数据平台网关：Spark ThriftServer vs Apache Kyuubi

在数据平台中，BI 工具、Ad-hoc 即席查询、Data Agent 等通常通过 JDBC 提交 Spark SQL，这就涉及 SQL 网关选型：

| 对比维度 | Spark ThriftServer (STS) | Apache Kyuubi（主流推荐） |
| :--- | :--- | :--- |
| **架构模型** | **单 Driver 进程**承载所有并发查询 | **Server 无状态网关 + 按租户/用户/连接动态拉起独立 Spark Engine（多 Driver）** |
| **多租户与隔离** | 差：所有用户共享一个 Driver JVM 和同一批 Executor，一个大查询 OOM 会拖垮所有人 | 强：可按 `USER` / `GROUP` / `CONNECTION` 级别隔离 Spark Engine，互不影响 |
| **高可用与扩展** | 单点瓶颈明显 | Kyuubi Server 支持多实例 HA（ZooKeeper/Etcd），Engine 按需启停、空闲自动释放 |
| **认证与权限** | 能力较弱 | 原生支持 Kerberos、LDAP、Ranger 细粒度鉴权与审计 |
| **平台落地场景** | 小规模测试或单团队内部使用 | **企业级数据平台 / BI 即席查询 / 湖仓统一查询网关标配** |

---

## 五、集群调度：Spark on YARN vs Spark on Kubernetes

数据平台演进中，常被问到 YARN 迁 K8s 的优劣与难点：

| 对比维度 | Spark on YARN | Spark on Kubernetes (K8s) |
| :--- | :--- | :--- |
| **生态成熟度** | 极其成熟，与 HDFS/Hive 深度融合，离线数仓存量主力 | 云原生趋势，容器镜像隔离，与在线服务/AI 算力混部友好 |
| **环境依赖管理** | 依赖宿主机环境或打 fat jar / 分发 conda 包，版本冲突多 | Docker 镜像天然解决 Python/PySpark/JDK/依赖版本隔离 |
| **Shuffle 痛点** | 有成熟的 **External Shuffle Service (ESS)**，Executor 缩容后 Shuffle 文件仍在 | K8s 原生无 NodeManager，动态扩容（DRA）时 Executor Pod 销毁会导致 Shuffle 数据丢失；生产需引入 **Remote Shuffle Service（如 Celeborn / Uniffle）** 或 PVC |
| **调度器能力** | Capacity / Fair Scheduler 原生支持队列、抢占、弹性配额 | 默认 kube-scheduler 偏向微服务，批处理需配合 **Volcano / YuniKorn** 实现队列与 Gang Scheduling |

---

## 六、Kyuubi、YARN、Spark、Hive 四者是什么关系？

一句话定位：
- **Kyuubi = 前台接待与管家**（统一接入、鉴权、按用户管引擎生命周期）
- **YARN = 物业与资源大管家**（管集群 CPU / 内存资源池与队列配额）
- **Spark = 后厨主厨**（分布式 SQL 计算引擎）
- **Hive（核心用 Metastore）= 菜谱与库房账本**（记库/表/字段/分区路径与统计信息）

```mermaid
flowchart LR
  Client["BI / 调度端<br/>提交 SQL"] -->|① JDBC 接入鉴权| Kyuubi["Kyuubi<br/>统一接入网关"]
  Kyuubi -->|② 申请拉起容器| YARN["YARN<br/>资源调度"]
  YARN -->|分配 Driver/Executor 容器| Spark["Spark<br/>分布式计算引擎"]
  Kyuubi -->|转发 SQL / 流式返回| Spark
  Spark <-->|③ 查表结构/分区/统计| HMS["Hive Metastore<br/>元数据账本"]
  Spark -->|④ 并行读写 Parquet/ORC| HDFS["HDFS / S3 / OSS<br/>底层存储"]
```

### 面试最容易混的 2 个区分
1. **Spark on Hive（主流） vs Hive on Spark（基本淘汰）**：
   - 在现代 Spark 数仓中，**Hive 被拆成两半**：保留 **Hive Metastore（HMS）** 做持久化元数据中心，用 **Spark SQL + Catalyst** 替代 Hive 原生计算引擎（MapReduce/Tez），底层共享同一份 HDFS Parquet/ORC 文件——这就是 **Spark on Hive**。
   - **Hive on Spark** 则是客户端连 HiveServer2、由 Hive 解析 SQL、仅把执行引擎从 MR 换成 Spark RDD，目前已基本退出主流。
2. **`spark-submit` 直连 YARN vs 走 Kyuubi**：
   - 凌晨 T+1 离线大宽表调度（DolphinScheduler/Airflow）可直接 `spark-submit --master yarn --deploy-mode cluster` 提交给 YARN；
   - BI 看板、Ad-hoc 即席查询、Data Agent 高并发短查询场景必须走 **Kyuubi**，避免冷启动并实现多租户引擎隔离。

---

## 七、高频面试题与标准答题思路

### Q1：一条 Spark SQL 提交后，Driver 具体做了哪些事？
> **答题骨架（4 步）**：
> 1. **解析与优化（Catalyst）**：词法/语法解析成 Unresolved Logical Plan → 查 Metastore 绑定表和列成 Analyzed Plan → 经 RBO/CBO（谓词下推、列裁剪、Join 策略选择）生成 Optimized Plan 和 Physical Plan。
> 2. **切分 Stage（DAGScheduler）**：将物理计划转成 RDD DAG，从后往前回溯，遇到宽依赖（Shuffle）就切分 Stage，窄依赖合并流水线。
> 3. **分发 Task（TaskScheduler）**：把就绪 Stage 按分区拆成 TaskSet，结合数据本地性（PROCESS_LOCAL → NODE_LOCAL → RACK_LOCAL → ANY）派发给 Executor。
> 4. **监控与动态调优（AQE）**：追踪 Task 状态与重试，Spark 3.x 下在每个 Shuffle Stage 结束后根据真实统计信息触发 AQE 动态重规划。

### Q2：为什么生产数仓调度一般不用 `client` 模式？
> **答题要点**：三点——① **资源隔离与雪崩风险**（调度机/边缘机跑了几百个并发 Driver 会直接 OOM 或网卡打满）；② **稳定性**（边缘机重启或进程断连会导致所有运行中任务失败）；③ **资源统一管控**（`cluster` 模式把 Driver 放进 YARN/K8s 容器里，受队列配额和监控体系统一管理）。

### Q3：为什么很多公司的数据平台用 Kyuubi 替代原生 Spark ThriftServer？
> **答题要点**：STS 是单 Driver 共享架构，存在 **Driver 单点瓶颈、OOM 连坐（一个慢/大查询拖垮全平台）、多租户队列隔离难** 三大痛点；Kyuubi 通过无状态网关 + 按用户/组动态拉起独立 Spark Engine，实现了租户隔离、资源按需弹性回收以及更完善的 HA 与权限集成。

### Q4：Spark on K8s 落地离线数仓最大的坑是什么？怎么解？
> **答题要点**：两个核心痛点——① **Shuffle 与动态扩容冲突**（Pod 缩容即丢盘，没有 YARN ESS），解法是引入 **Remote Shuffle Service（RSS，如 Apache Celeborn / Apache Uniffle）** 实现 Shuffle 存算分离；② **批调度队列能力弱**，解法是引入 **Apache YuniKorn** 或 **Volcano** 提供层级队列与资源抢占。

### Q5：什么情况下窄依赖算子也会触发性能问题？
> **答题要点**：窄依赖虽不产生 Shuffle，但如果上游分区数过少（并行度不够）或单个分区数据量过大（如单个超大不可切分压缩文件 `.gz`），依然会导致单 Task 内存溢出或严重长尾；此外 `coalesce` 缩小分区数虽然默认不 Shuffle，但如果放得太靠前，会反向导致上游整个 Stage 并行度被迫降低。

---

## 八、本讲自测清单
- [ ] 能脱口而出 Application / Job / Stage / Task 的划分依据
- [ ] 能解释为什么“遇宽依赖切 Stage”，以及同 Stage 内为什么高效
- [ ] 能讲清 `client` vs `cluster` 模式在数仓生产中的取舍
- [ ] 能对比 ThriftServer vs Kyuubi、YARN vs K8s 的核心差异与解法
- [ ] 能用 1 分钟讲清 Kyuubi / YARN / Spark / Hive Metastore 四者的协作链路与 Spark on Hive 的含义
