# 第 3 讲：Shuffle 机制、溢写（Spill）与 ESS / RSS 架构

> 适用岗位：**数仓开发 / 数据平台开发**
> 核心目标：吃透 SortShuffle 三种写盘路径、Spill 溢写原理、Shuffle Fetch 流控，以及数据平台从 **ESS** 演进到 **RSS（Celeborn / Uniffle）** 的底层逻辑。

---

## 一、为什么 Shuffle 是 Spark 最大的性能杀手？

一次 Shuffle 串起了分布式系统里最贵的 4 个操作：
1. **序列化 / 反序列化（CPU）**
2. **本地磁盘读写与 Spill 溢写（Disk I/O）**
3. **全网 M × R 交叉拉取（Network I/O）**
4. **内存缓冲与排序（Execution Memory & GC）**

---

## 二、Shuffle Write：为什么淘汰 HashShuffle，SortShuffle 有哪 3 种路径？

### 1. 历史背景：HashShuffle 为什么被淘汰？
早期 Spark 1.x 的 `HashShuffle` 会让每个 Map Task 为下游每个 Reduce 分区直接建一个磁盘文件，总文件数高达 **`M × R`**（例如 1000 Map × 1000 Reduce = **100 万个小文件**），瞬间打爆文件系统 inode 和内存写缓冲区。Spark 2.0 已彻底移除 HashShuffle，全面统一为 **SortShuffle**。

### 2. SortShuffle 的核心思想
不管下游有多少个 Reduce 分区，每个 Map Task 最终只产出 **2 个文件**：
- **`shuffle.data`**：按 `partitionId` 排好序拼接在一起的数据大文件；
- **`shuffle.index`**：记录每个 `partitionId` 在 `.data` 中的起始偏移量（Offset）。

总文件数从 `M × R` 骤降到 **`2 × M`**。

### 3. SortShuffle 的 3 种执行路径（面试高分区分）

| 写盘模式 | 触发条件 | 核心做法 | 适用场景 / 优缺点 |
| :--- | :--- | :--- | :--- |
| **1. 普通 SortShuffle** (`SortShuffleWriter`) | 需要 Map 端预聚合（如 `reduceByKey` / `GROUP BY` 局部聚），或不满足下面两种条件 | 写入内存结构（`PartitionedAppendOnlyMap` / `Buffer`）→ 内存不足触发 **Spill 溢写** → Task 结束多路归并成 1 个 `.data` + `.index` | 最通用；有排序与归并开销 |
| **2. Bypass 免排序模式** (`BypassMergeSortShuffleWriter`) | **无 Map 端预聚合** + `Reduce 分区数 ≤ spark.shuffle.sort.bypassMergeThreshold`（默认 `200`） | 跳过内存排序！先按分区写 `R` 个临时文件，最后直接按顺序拼接成 `.data` + `.index` 并删临时文件 | 省掉排序 CPU；但分区数不能太大（否则同时开太多文件句柄） |
| **3. Tungsten Unsafe 模式** (`UnsafeShuffleWriter`) | 序列化器支持重定位（Kryo / Spark SQL `UnsafeRow`）+ **无 Map 端预聚合** + 分区数 `< 1677万` | 直接把数据序列化成紧凑二进制，仅对 `(partId, 内存指针)` 数组排序，合并时用 `transferTo` 零拷贝拼接 | **Spark SQL 主力高速通道**：几乎零 GC、CPU/内存效率最高 |

---

## 三、Shuffle Read（Fetch）与溢写（Spill）

1. **查位置**：Reduce Task 向 Driver 上的 **`MapOutputTracker`** 询问自己负责的 `桶 k` 在哪些节点上。
2. **流控拉取**：并发向各上游节点拉取数据块，受以下核心参数保护（防止拉太快把 Reduce 内存打爆）：
   - `spark.reducer.maxSizeInFlight`（默认 `48MB`）：单个 Reduce Task 同时在途拉取的数据缓冲上限；
   - `spark.reducer.maxReqsInFlight`：同时发出的拉取请求数上限；
   - `spark.shuffle.io.maxRetries` / `retryWait`：网络抖动/上游 GC 时的重试次数与等待时间（数仓遇到 `FetchFailedException` 常见调优项）。
3. **内存溢写（Spill）**：
   - 无论 Map 端还是 Reduce 端，当 Execution 内存不足时都会把内存中的数据排序后**溢写（Spill）到磁盘临时文件**。
   - **Spark UI 排查信号**：如果在 Stage 详情里看到 **`Spill (Memory)` 和 `Spill (Disk)` 数值很大**，说明该 Stage 内存吃紧或存在严重数据倾斜，应考虑调大单 Executor 内存、调大 Shuffle 分区数或治理倾斜。

---

## 四、数据平台核心演进：ESS vs RSS（Celeborn / Uniffle）

| 维度 | YARN External Shuffle Service (ESS) | Remote Shuffle Service (RSS，如 Celeborn / Uniffle) |
| :--- | :--- | :--- |
| **架构模式** | **Pull（拉取）**：常驻在每台 YARN NodeManager 里的守护进程 | **Push（推送）**：独立的远程 Shuffle 存储集群 |
| **解决的核心问题** | 开启 **动态缩容（DRA）** 后，上游 Executor 退出后仍由 ESS 替它提供 Shuffle 文件读取 | 解决 K8s Pod 缩容丢盘、大 Shuffle 把单机本地盘写爆、以及海量随机小 I/O 拖垮磁盘 |
| **磁盘 I/O 形态** | 每个 Reduce 要去所有 M 台机器随机读小段（`M × R` 次随机读） | Map 端把相同 Partition 推送聚合为连续大文件，Reduce 端**顺序读** |
| **容错与成本** | 单机盘坏/盘满即触发 `FetchFailedException` 重算上游 Stage | 支持多副本容错，Executor 无状态可随时弹性缩容，完美适配 **Spark on K8s** |

---

## 五、高频面试题与标准答题思路

### Q1：生产遇到 `FetchFailedException` 怎么排查和解决？
> **答题骨架（先因后果）**：
> `FetchFailedException` 本质是**下游 Reduce Task 去上游节点拉 Shuffle 文件失败了**，常见 4 大原因与解法：
> 1. **上游 Executor OOM / Full GC 卡死**：导致心跳或 Shuffle 拉取超时 → 加大 Executor 内存/Overhead、调大 `spark.shuffle.io.maxRetries` 和 `retryWait`、开启 **ESS**（让 NodeManager 托管 Shuffle 文件，不依赖 Executor 存活）。
> 2. **单机本地 Shuffle 盘被打满**：大表 Shuffle 或倾斜把某台机器盘写爆 → 治理数据倾斜、调大 `shuffle.partitions` 分散单分区大小，或平台侧引入 **RSS（Celeborn）**。
> 3. **单次拉取过大/网络拥塞**：适当调低 `spark.reducer.maxSizeInFlight`（如从 48M 降到 24M）或限制 `maxReqsInFlight`。
> 4. **Spark 3 遇到超大单分区（>2GB 限制）**：某些旧版本单个 Shuffle Block 超 2GB 会直接报错 → 增大分区数或开启 AQE Skew Join 拆分倾斜分区。

### Q2：`spark.sql.shuffle.partitions` 默认 200 有什么问题？怎么设？
> **答题要点**：
> - 默认 `200` 对小表来说太多（产生 200 个几 KB 的小文件 + 调度开销），对 TB 级大表来说太少（单分区几十 GB 直接 Spill 甚至 OOM）。
> - **最佳实践**：Spark 3.x 强烈建议开启 **AQE 动态合并分区**（`spark.sql.adaptive.coalescePartitions.enabled=true`），把初始 `shuffle.partitions` 设大一些（如 `1000~2000` 保证大表不 OOM），让 AQE 根据真实 Shuffle 数据量自动把小分区合并到合适大小（目标单分区 `64MB~128MB`）。

---

## 六、本讲自测清单
- [ ] 能讲清 SortShuffle 为什么把文件数从 `M × R` 降到 `2 × M`
- [ ] 能区分 SortShuffle 的普通模式、Bypass 模式与 Tungsten Unsafe 模式
- [ ] 知道 Spark UI 里 `Spill (Memory)` / `Spill (Disk)` 偏高代表什么
- [ ] 能讲清 ESS 的作用，以及为什么 K8s / 超大集群要演进到 RSS（Celeborn / Uniffle）
- [ ] 能系统回答 `FetchFailedException` 的 4 个常见诱因与排查手段
