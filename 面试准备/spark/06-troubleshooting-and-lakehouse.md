# 第 6 讲：线上故障复盘、Spark UI 指标快诊与湖仓集成

> 适用岗位：**数仓开发 / 数据平台开发**
> 核心目标：掌握 1 分钟通过 Spark UI 定位瓶颈的 SOP、4 大线上故障复盘话术，以及 Spark 与 Iceberg / Hudi / Delta 湖仓一体的核心机制与运维坑。

---

## 一、Spark UI 1 分钟定位瓶颈 SOP

拿到一个跑得慢或挂掉的 Spark 作业，按下面顺序看 Spark UI：

1. **SQL / DAG Tab（先看计划对不对）**：
   - 检查是否误走 `BroadcastNestedLoopJoin` / `CartesianProduct`；
   - 数 `Exchange` 次数，确认是否发生多余 Shuffle；
   - Spark 3.x 看 **AQE** 是否把大分区拆分（Skew）或把空/小分区合并（Coalesce）。
2. **Stages Tab → Summary Metrics（看分位数：Min / 25th / Median / 75th / Max）**：

| Spark UI 异常信号 | 几乎确定的根因 | 优先排查与解法 |
| :--- | :--- | :--- |
| **`Max` 耗时远大于 `Median`**（如中位数 6s，最大 40min）且 `Shuffle Read Max` 极大 | **数据倾斜（长尾 Task）** | 查 NULL/空串/热点 Key → 过滤或加盐、开 AQE Skew Join、热点拆分 |
| **`GC Time` 占 `Duration` > 10%~20%** | **JVM 堆压力大 / 指针压缩失效** | 单 Executor 堆压回 `16~30GB`、用 G1GC、缓存改序列化、优化低效 UDF |
| **`Spill (Memory)` / `Spill (Disk)` 很大** | **Execution 内存吃紧** | 调大 `shuffle.partitions`（配合 AQE）、减少单 Executor 核数、加内存 |
| **`Scheduler Delay` / `Task Deserialization` 极高** | **Driver 忙 / 小文件太多导致 Task 爆炸** | 合并输入小文件（调大 `maxPartitionBytes`）、不要在闭包里广播超大对象 |
| **`Shuffle Read Blocked Time` 占比高** | **网络拥塞或上游盘慢/GC** | 开启 ESS / 迁移 RSS（Celeborn）、调小 `maxSizeInFlight` |

---

## 二、线上 4 大高频故障复盘模板（面试直接用）

### 故障 1：作业卡在 99%（199/200 Task）超时或 OOM
- **现象**：绝大多数 Task 秒级结束，最后 1~2 个 Task 跑几十分钟甚至 OOM。
- **定位**：打开 Stage 详情看 `Shuffle Read Size` 分位数，确认单 Task 吞下数 GB~数十 GB 数据；抽样 `GROUP BY join_key ORDER BY count(*) DESC LIMIT 10` 找出倾斜 Key。
- **根治**：
  - 脏数据（`NULL` / `''` / `-1`）：先过滤或给 `NULL` 拼随机前缀（不参与关联）；
  - Join 倾斜：开启 Spark 3 **AQE Skew Join**（自动拆分倾斜分区并复制另一侧数据），或把热点 Key 拆出来单独 `BroadcastHashJoin` 再 `UNION ALL`；
  - GroupBy 倾斜：**两阶段聚合**（第一阶段 Key 拼 `0~N` 随机盐做局部聚合，第二阶段去掉盐做全局聚合）。

### 故障 2：`Container killed by YARN for exceeding memory limits`（堆外 OOM）
- **现象**：Exit Code `143` 或 `137`，但看 GC 日志发现 JVM 堆内根本没满。
- **根因**：触发的是 **Off-Heap（堆外内存）** 超限——包括 Parquet/ORC 向量化解压缓冲、Netty Shuffle 堆外缓冲、PySpark Python 进程、C++/JNI 原生库，突破了 `spark.executor.memoryOverhead`（默认仅堆内的 10%）。
- **根治**：调大 `spark.executor.memoryOverhead`（如提到 20%~30% 或 `4G~6G`）；降低单 Executor 核数减少并发缓冲区；必要时调小 `spark.reducer.maxSizeInFlight`。

### 故障 3：Driver OOM 或心跳超时失联
- **常见 3 大元凶**：
  1. 代码写了 `df.collect()` / `toPandas()` 把大表拉回 Driver；
  2. Broadcast 表过大（或多个广播表同时常驻 Driver 内存）；
  3. 扫描的表有几十万个分区/小文件，`FileStatus` 元数据直接把 Driver 堆打爆。
- **根治**：严禁大表 `collect`；合理控制 `autoBroadcastJoinThreshold`；治理小文件或升级 **Iceberg/Hudi** 利用 Metadata Table 避免扫描 NameNode。

### 故障 4：`FetchFailedException` 引发 Stage 级联重算
- **根因**：上游 Executor OOM/Full GC 卡死，或某台 Worker 本地 Shuffle 盘写满，导致下游拉桶失败。
- **根治**：YARN 上必须开启 **ESS**（NodeManager 托管 Shuffle 文件），调大 `spark.shuffle.io.maxRetries` / `retryWait`；大规模或 K8s 集群引入 **RSS（Apache Celeborn / Uniffle）** 彻底实现 Shuffle 存算分离。

---

## 三、湖仓一体（Lakehouse）：Spark × Iceberg / Hudi / Delta

### 1. 为什么现代数仓要从 Hive 表升级到湖表格式？
传统 Hive 表本质是“**HMS 记目录 + 读时 `listStatus` 扫目录**”，存在 3 大硬伤：
1. **不支持行级 `UPDATE / DELETE / MERGE INTO`**，改几条历史数据也得重写整个分区；
2. **无 ACID 并发隔离**，`INSERT OVERWRITE` 写到一半被下游读到空数据或半成品；
3. **小文件/多分区的 NameNode 瓶颈**：每次规划都要向 HDFS NameNode 发起海量 `listStatus`。

**湖表（Iceberg / Hudi / Delta）的破局之道**：
在底层 Parquet/ORC 文件之上引入 **Snapshot（快照）+ Manifest（文件清单与列级 Min/Max 统计）元数据层**：
- **ACID 事务**：写入生成新文件，最后原子切换最新 Snapshot 指针，读写互不阻塞；
- **Time Travel（时间旅行）**：随时查历史某个版本/时间点的数据，方便数据审计与秒级回滚；
- **Schema Evolution**：安全加减列、重命名列、扩宽类型，无需重刷历史数据；
- **隐藏分区（Iceberg 杀手锏）**：无需建冗余 `dt` 分区列，按 `event_time` 查询自动推导分区裁剪，彻底告别 `substr(dt, 1, 6)` 导致分区裁剪失效的坑。

### 2. COW vs MOR 选型（面试必考）

| 维度 | COW（Copy-on-Write，写时复制） | MOR（Merge-on-Read，读时合并） |
| :--- | :--- | :--- |
| **写入机制** | 更新 1 行也要重写整个受影响的 Parquet 文件 | Base Parquet 不动，变更以 Delta Log 追加写入（秒级） |
| **读写特征** | **写慢读快**（查询直读 Parquet，零合并开销） | **写快读稍慢**（查询需现场合并 Base + Delta Log） |
| **适用场景** | **T+1 离线数仓宽表、ADS 层、BI 高频查询** | **Flink CDC 近实时入湖、高频 Upsert 的 ODS/DWD 层** |
| **运维重点** | 关注写入放大与小文件 | **必须配异步 Compaction**，否则 Delta Log 越积越多查询雪崩 |

### 3. 湖仓平台运维必做的 3 项定期治理（否则越跑越慢、账单暴涨）
1. **Compaction（小文件合并）**：定期将大量小 Parquet / Delta Log 合并成目标大小（如 `128MB~512MB`）的大文件，兼顾 Z-Order / 排序聚簇提升过滤跳过率；
2. **Expire Snapshots（快照过期清理）**：只保留最近 N 天（如 3~7 天）的快照，释放不再被引用的旧版本数据文件，避免存储成本无限膨胀；
3. **Remove Orphan Files（孤儿文件清理）**：清理因作业失败/被 Kill 残留在存储上、未被任何 Snapshot 引用的垃圾文件。

---

## 四、本讲自测清单
- [ ] 能根据 Spark UI 的 `Duration 分位数`、`GC Time`、`Spill`、`Overhead Exit Code` 1 分钟定位根因
- [ ] 能清晰复盘一个“99% 长尾倾斜”或“堆外 OOM”的排查与治理过程
- [ ] 能讲清湖表（Iceberg/Hudi/Delta）相比传统 Hive 表解决了哪 3 个核心痛点
- [ ] 能准确对比 COW vs MOR 的适用场景，并说出湖仓必做的 3 项定期治理（Compaction / Expire Snapshots / Orphan Files）
