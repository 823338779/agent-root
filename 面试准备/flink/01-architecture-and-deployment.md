# 第 1 讲：Flink 核心架构、执行模型与部署模式

> 配合交互图食用：[01-architecture-visual.html](./01-architecture-visual.html)（本讲 5 组互动图解，支持离线浏览器直接打开）
> 适用岗位：**数仓开发 / 数据平台开发**
> 核心目标：把刚学完的 Spark 架构映射到 Flink（秒懂异同），吃透 **JM/TM、Task Slot 共享、Operator Chain** 与 **Session / Per-Job / Application 三种部署模式**。

---

## 一、从 Spark 映射到 Flink：核心角色秒懂

| 概念维度 | Spark（批优先 / 微批） | Flink（原生流优先） | 核心差异 |
| :--- | :--- | :--- | :--- |
| **控制大脑** | Driver（Catalyst + DAGScheduler + TaskScheduler） | **JobManager**（Dispatcher + JobMaster + ResourceManager） | JobManager 还负责定期发起分布式 **Checkpoint** 快照 |
| **计算节点** | Executor（JVM 线程池） | **TaskManager**（JVM 进程，内部切分为多个 **Task Slot**） | Flink 算子**常驻内存**，数据事件逐条推送，无批 Stage 同步屏障 |
| **并发槽位** | Executor Cores（1 Core ≈ 1 Task） | **Task Slot**（静态划分托管内存，可共享同作业不同算子） | Flink Slot 隔离内存但默认不严格隔离 CPU |
| **算子合并优化** | 同 Stage 窄依赖流水线 + CodeGen | **Operator Chain（算子链）** | 相同并行度、One-to-One 传输的相邻算子合进同一线程，零序列化开销 |

### JobManager 内部三大组件（面试必问）
1. **Dispatcher**：提供 REST 接口与 Web UI，负责接收客户端提交的作业，并为每个作业拉起一个专属的 **JobMaster**。
2. **JobMaster**：单个作业的真正大脑，负责把 JobGraph 转为 ExecutionGraph、向 ResourceManager 申请 Slot、调度 SubTask、定期触发并协调 **Checkpoint**。
3. **ResourceManager**：Flink 内部的资源管家，负责对接底层 YARN / K8s 申请容器，并管理所有 TaskManager 上报的 **Task Slot**。

---

## 二、核心概念：Task Slot 共享与 Operator Chain（面试高频）

### 1. Operator Chain（算子链）
- **定义**：把满足条件（**并行度相同 + 上下游是 One-to-One 转发（无 `keyBy`/`rebalance`）+ 同属一个 SlotSharingGroup**）的多个相邻算子（如 `Source → Map → Filter`）合并成一个 **Task**，放在**同一个线程**里顺序执行。
- **好处**：避免算子之间的对象序列化/反序列化、网络缓冲拷贝和线程上下文切换，极大降低延迟、提升吞吐。
- **注意**：某些重算子（如复杂异步/CPU 密集 UDF）如果和其他算子绑死在同一线程可能互相拖累，可通过 `disableChaining()` 或 `startNewChain()` 手动断链。

### 2. Task Slot 共享（Slot Sharing）
- **核心规则**：默认情况下，**同一个作业中不同算子的 SubTask 可以共享同一个 Task Slot**（但同一个算子的多个并行 SubTask 不能进同一个 Slot）。
- **直接推论（必考计算题）**：
  > 一个 Flink 作业总共需要多少个 Slot？
  > **答案 = 作业中所有算子的「最大并行度」**（而不是所有算子并行度相加！）。
  - 例：`Source(p=2) → Map(p=4) → KeyBy/Agg(p=4) → Sink(p=2)`，默认 Slot 共享下只需要 **`4` 个 Slot** 就能跑起来！
- **好处**：① 资源利用率高（轻算子 Source/Sink 和重算子 Window/Agg 放一起互补）；② 容易估算集群所需 Slot 总数。

---

## 三、作业执行的 4 层图转换（面试加分项）

```text
StreamGraph（客户端根据代码/SQL 生成的逻辑流图）
 └── JobGraph（合并 Operator Chain 算子链，提交给 JobManager）
      └── ExecutionGraph（JobManager 按并行度展开为可并行的 SubTask 图）
           └── 物理执行图（实际部署到各 TaskManager Slot 中运行的 Task 线程）
```

---

## 四、三大部署模式对比（实时平台架构必考）

| 对比维度 | Session（会话模式） | Per-Job（单作业模式，1.15 已废弃） | Application（应用模式，**生产唯一推荐**） |
| :--- | :--- | :--- | :--- |
| **`main()` 在哪跑？** | **Client 提交机** | **Client 提交机**（高并发提交易把提交机打爆） | **集群内的 JobManager 容器**（彻底解放提交机！） |
| **集群隔离性** | 差：多作业共享 JM 与 TM，一人 OOM 全员雪崩 | 强：每个作业独占一套集群 | **强**：每个应用独占一套集群，结束即销毁 |
| **启动速度** | 最快（复用常驻集群） | 较慢（每次申请容器） | 较慢（每次申请容器） |
| **适用场景** | 本地开发调试、短平快 Ad-hoc 交互查询 | 老版本 YARN 存量任务（正逐步迁移） | **生产实时数仓 / Flink on YARN & K8s 标配** |

### Flink on K8s 实战追问（高频澄清）
1. **K8s 里 JM 和 TM 都在吗？**
   - **都在**！先由 K8s 拉起 **JobManager Pod**，再由 JM 按需调用 K8s API 动态拉起多个 **TaskManager Pod**。
2. **JobManager 是分布式的吗？**
   - **单作业视角**：是 **Active-Standby 主备高可用**（通过 K8s ConfigMap 选主，同一时刻仅 1 个 Leader JM 干活，因为只管控制面不碰数据流）；
   - **平台全局视角**：Application 模式下，公司数百个作业各自拥有独立 JM，天然分散运行在全集群各节点上。
3. **为什么 Flink 比 Spark 更容易迁 K8s？**
   - Spark 迁 K8s 最大痛点是 Pod 缩容丢本地 Shuffle 盘（需额外搭 Celeborn/Uniffle）；Flink 流计算不依赖本地 Shuffle 盘，状态靠 Checkpoint 存 S3/HDFS，天然契合 K8s。
4. **“只提交一条 SQL 就能在 K8s 跑起来”背后发生了什么？**
   - K8s 本身不认识 SQL；实时数据平台（如 StreamPark/Dinky/自研平台）会把 **SQL（含 Source/Sink DDL）+ 含 Connector JAR 的基础镜像 + 并行度/内存/Checkpoint/State TTL** 渲染成 `FlinkDeployment` YAML 交给 **Flink K8s Operator**，由 JM 里的通用 SQL Runner 解析并动态拉起 TM Pod 7×24 运行。

---

## 五、Flink 如何做并行计算？（横向 + 纵向 + 路由 + KeyGroup）

### 1. 三板斧并行模型
- **横向数据并行**：每个算子按并行度 `P` 复制成 `P` 个 **SubTask**，分散在多台 TM 的 Slot 里并发处理不同数据分片。
- **纵向流水线并行**：Source、Map、Agg、Sink 同时常驻内存运转，数据逐条推送，无 Spark 批 Stage 同步屏障。
- **算子间 3 种核心数据分发策略**：
  - **Forward（1对1 直传）**：并行度相同且无 Shuffle，直接合并进同一 **Operator Chain** 线程，零网络开销；
  - **KeyBy（按 Key 路由）**：按 KeyGroup 路由保证相同 Key 必进同一 SubTask，每个 SubTask 维护自己那批 Key 的本地 State（无锁）；
  - **Rebalance（Round-Robin 轮询）**：均匀打散上游流量倾斜。

### 2. KeyGroup（键组）与无损扩缩容机制
- **为什么需要 KeyGroup？** 如果直接 `hash(key) % P`，并行度 `P` 一变所有 Key 归属全乱，必须反序列化全量 State 重算 Hash。
- **两步映射**：
  1. `Key → KeyGroup`（永久固定）：`keyGroupId = murmurHash(key) % maxParallelism`（默认 128，大作业上线前建议设 512/1024，**上线后不可改**）；
  2. `KeyGroup → SubTask`（按连续区间切分）：例如 `maxParallelism=8`，`P=2` 时 `SubTask 0` 管 `KG0~3`；扩容到 `P=4` 时，`SubTask 0` 管 `KG0~1`，`SubTask 1` 管 `KG2~3`。
- **扩容时旧 `SubTask 0` 里的 `KG2~KG3` 怎么交接？**
  - ① 旧 `SubTask 0` 将 `KG0~3` 写入外部共享存储（S3/HDFS）的快照后退出；
  - ② 重启 `P=4` 个新 SubTask，新 `SubTask 0` 从该快照**只认领 `KG0~1`**，新 `SubTask 1` 从同一快照**只认领 `KG2~3`**；
  - ③ 恢复后上游按新路由表将 `KG2~3` 新数据发给新 `SubTask 1`，无缝续接。
- **快照物理上按 KG 分文件存吗？**
  - **不会每 KG 建独立小文件**（防小文件风暴），而是逻辑严格隔离：
    - **Savepoint / HashMap 全量快照**：同一文件内按 `[KG0 | KG1 | KG2 | KG3]` 顺序分段存放 + 元数据记 `KeyGroupRangeOffsets`，恢复时直接 `seek(offset)` 精准读取；
    - **RocksDB 增量 Checkpoint**：增量上传 SST 文件，每条 Key 开头拼 **2 字节 `keyGroupId` 前缀** 并按字典序排列，新 SubTask 拉取 SST 后按前缀范围裁剪出属于自己的 KG。

---

## 六、深入对比：Spark Stage vs Flink 算子链、SQL 跨机判断与跨 TM 流式 Shuffle

### 1. Flink 有类似 Spark RDD 和 Stage 的划分吗？
- **对应 RDD → `DataStream`（SQL 层为 `Dynamic Table`）**：Spark RDD 是有界批数据集合，Flink DataStream 是无界事件流。
- **对应 Stage → 流模式下没有“批屏障式的 Stage”，最接近的是 `Operator Chain（算子链 / JobVertex）`**：
  - **空间上**都按 Shuffle 切成了前后多段；
  - **时间上**本质不同：Spark 是**接力赛**（Stage 0 必须全量落盘结束，Stage 1 才启动）；Flink 是**工厂流水线**（前后算子链从第 1 秒起同时开机常驻，逐条实时推送）。
  - *注：仅当 Flink 切到 `BATCH` 批模式跑有界表时，才会按 Blocking Shuffle 切分成类似 Stage 的 Pipelined Region。*

### 2. 算子链（Operator Chain）深度解析
- **本质**：将满足条件的相邻算子（如 `Source → Filter → Map`）合并进**同一个 Task（同一个线程）**，数据通过普通 Java 方法直调（`collect()`）传递，**零序列化、零线程切换、零网络缓冲拷贝**。
- **合并的 4 个硬性条件**（缺一即断链）：
  1. 上下游**并行度相同**；
  2. 上下游是 **One-to-One（Forward）** 传输（无 `keyBy` / `rebalance` / `broadcast`）；
  3. 属于同一个 **`SlotSharingGroup`**；
  4. 链接策略允许（未手动调 `disableChaining()` / `startNewChain()`）。
- **何时手动断链？** 排查 Web UI 单算子反压/耗时瓶颈，或隔离高 CPU 消耗的重算子（大 JSON 解析、复杂正则、模型推理 UDF）。

### 3. 实战 SQL 一眼判断：同机直通 vs 跨机转发

```sql
-- 【情况 1：全程同机同线程 · 无 Shuffle（1 条算子链）】
-- WHERE / CAST / CASE WHEN / 维表 Lookup Join 均为单行处理，不跨机
INSERT INTO dwd_order_detail
SELECT order_id, user_id, city, CAST(amt AS DECIMAL(18, 2)) AS order_amt,
       CASE WHEN pay_type = 1 THEN '微信' ELSE '其他' END AS pay_channel
FROM ods_order_kafka
WHERE order_status = 'PAID' AND amt > 0;

-- 【情况 2：触发 keyBy 跨机转发 · 断开算子链】
-- GROUP BY / COUNT(DISTINCT) / 双流 JOIN 需把相同 Key 汇聚到同一 SubTask
INSERT INTO ads_city_gmv_rt
SELECT city, COUNT(DISTINCT order_id) AS order_cnt, SUM(order_amt) AS total_gmv
FROM dwd_order_detail
GROUP BY city;   -- 按 city 哈希路由，跨 TaskManager 推送给对应 Agg SubTask
```

### 4. 算子链间的「流式 Shuffle」与跨 TaskManager 转发
- **算子链之间确实靠 Shuffle 转发数据**，但 Flink 流式 Shuffle（**Pipelined / Push**）与 Spark 批 Shuffle（**Blocking / Pull**）有本质差异：
  - **不落本地磁盘**：全程走 Netty 堆外内存缓冲区，攒满极小一块（或达 `buffer-timeout` 默认 100ms）立刻 TCP 推送给下游；
  - **自带反压流控**：下游缓冲一满，通过 Credit-based 机制逐级通知上游降速；
  - **跨 TM 点对点直连**：多个 TaskManager 之间通过 Netty TCP 长连接（多路复用）直接互传数据，**绝不经过 JobManager**；目标 SubTask 碰巧在本机 TM 时走 `LocalInputChannel`（纯本机内存，不走网卡）。

---

## 七、高频面试题与标准答题思路

### Q1：Flink 的 Task Slot 和 Spark 的 Executor Core 有什么区别？
> **答题要点**：
> 1. 两者都是 Worker JVM 里的并发执行槽位；
> 2. **内存隔离**：Flink 的 Slot 会把 TaskManager 的**托管内存（Managed Memory，如 RocksDB/排序）按 Slot 数静态均分隔离**，但 **CPU 默认不强隔离**；
> 3. **任务生命周期**：Spark 的 Core 跑完一个批 Task 就释放给下一个 Stage 的 Task；Flink 的 Slot 里通过 **Slot 共享** 常驻一整条流式算子流水线，持续消费无界流。

### Q2：为什么生产环境几乎都从 Per-Job 迁到了 Application 模式？
> **答题要点**：核心解决 **Client 提交机单点瓶颈**。Per-Job 虽然集群隔离了，但用户代码的 `main()`、下载依赖 JAR、构建 JobGraph 依然在提交机（如实时开发平台 Web 节点）上跑，大促或集群重启瞬间同时拉起几百个实时任务会把平台提交机直接打挂；Application 模式把 `main()` 下沉到集群内部各自的 JobManager 容器里执行，平台只发轻指令，彻底解耦。

### Q3：一个作业 `Source(2) -> Map(4) -> Agg(8) -> Sink(2)`，至少需要几个 Slot？如果把 `Map` 设为独立 SlotSharingGroup 呢？
> **答题要点**：
> - 默认都在 `default` 共享组：取最大并行度 = **`8` 个 Slot**；
> - 如果 `Map(4)` 单独设了新的 SlotSharingGroup，它不能和别人共享 Slot，此时需要 `8 + 4 = 12` 个 Slot。

---

## 八、本讲自测清单
- [ ] 能讲清 JobManager 三大组件（Dispatcher / JobMaster / ResourceManager）的分工
- [ ] 能讲清 Operator Chain 的 4 个合并条件、手动断链场景，以及 Slot 共享的计算规则
- [ ] 能用 30 秒对比 Session / Per-Job / Application 模式（核心看 `main()` 在哪跑 + 隔离性）
- [ ] 能讲清 Flink on K8s（JM/TM Pod、主备 HA、Operator 编排 SQL 链路）相比 YARN 的优势
- [ ] 能讲清 KeyGroup 扩容交接流程，以及 Savepoint 分段 Offset vs RocksDB SST 2 字节前缀存储机制
- [ ] 能讲清 Spark 落盘 Stage Shuffle vs Flink 内存流式 Shuffle（及跨 TM 点对点转发机制）
