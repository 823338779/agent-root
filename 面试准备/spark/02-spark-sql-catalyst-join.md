# 第 2 讲：Spark SQL、Catalyst 优化器、三种 Join 策略与 EXPLAIN 解读

> 适用岗位：**数仓开发 / 数据平台开发**
> 核心目标：搞懂 SQL 怎么变成极致字节码、三种 Join 的原理与踩坑、以及拿到一条慢 SQL 时如何 30 秒看懂 `EXPLAIN`。

---

## 一、Catalyst + Tungsten：一条 SQL 的 5 阶段变形记

Spark SQL 之所以比手写普通 RDD 快得多，核心靠两大引擎：
- **Catalyst（优化器）**：让你**算得聪明**（少读数据、少做 Shuffle、选对 Join）。
- **Tungsten（钨丝计划）**：让你**算得极快**（全阶段代码生成 + 堆外紧凑二进制内存 `UnsafeRow`，大幅减少 GC）。

```mermaid
flowchart LR
  SQL["SQL 文本"] --> U["① Unresolved<br/>ANTLR 语法树"]
  U -->|"Analyzer 查 Metastore"| A["② Analyzed<br/>绑定表/列/类型"]
  A -->|"RBO 规则优化"| O["③ Optimized<br/>谓词下推/列裁剪"]
  O -->|"CBO 代价优化"| P["④ Physical Plan<br/>选 BHJ/SMJ/SHJ"]
  P -->|"Tungsten CodeGen"| C["⑤ Java 字节码<br/>堆外 UnsafeRow"]
```

### 1. RBO（基于规则的优化）三大数仓神技
- **谓词下推（Predicate Pushdown）**：把 `WHERE` 过滤条件尽量推到 `JOIN` 之前、甚至推到 Parquet/ORC 文件扫描层（利用 RowGroup 的 Min/Max 统计直接跳过无关数据块）。
  - **注意下推失效坑**：`LEFT JOIN` 中写在 `WHERE` 里的**右表条件**会把左连接变成内连接；对分区字段/过滤列套函数（如 `substr(dt, 1, 6) = '202612'`）会导致**分区裁剪和下推失效**！
- **列裁剪（Column Pruning）**：Parquet/ORC 是列式存储，只读取 SQL 实际用到的列，绝不 `SELECT *`。
- **常量折叠（Constant Folding）**：把 `1 + 1`、`date_add('2026-12-16', -1)` 等常量表达式提前算好，不用每行重复计算。

### 2. CBO（基于代价的优化）
- 结合 Hive Metastore 中的表统计信息（表大小、行数、列基数 NDV），估算不同物理计划的 CPU + I/O 代价，决定 **Join 策略** 和 **多表 Join 顺序（Join Reorder）**。
- **前提**：需要定期收集统计信息（`ANALYZE TABLE ... COMPUTE STATISTICS`），否则 CBO 拿不到准确大小，容易误判；Spark 3.x 引入 **AQE** 后，可在运行时用真实 Shuffle 大小动态纠偏。

### 3. Tungsten 两大杀手锏
- **WholeStageCodeGen（全阶段代码生成）**：传统火山模型（Volcano）每条数据每过一个算子都要调一次虚函数 `next()`；Tungsten 把同一 Stage 里多个算子直接拼成一个紧致的 Java `for` 循环，消除虚函数调用（在 `EXPLAIN` 里带 `*(数字)` 星号即表示命中）。
- **堆外紧凑内存（`UnsafeRow`）**：绕开 Java 对象头和指针膨胀，把一行数据直接按紧凑字节数组存放在内存里，大幅降低 JVM GC 停顿。

---

## 二、数仓面试第一高频：Spark SQL 三种核心 Join 策略

| Join 策略 | 适用场景 | 是否 Shuffle | 是否 Sort | 内存/OOM 风险 | 核心触发条件 |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **BroadcastHashJoin (BHJ)** | **大表 ⋈ 小表**（最快） | 否（仅广播小表） | 否 | 小表过大易打爆 **Driver / Executor** | 小表 ≤ `spark.sql.autoBroadcastJoinThreshold`（默认 `10MB`，生产常调 `50~100MB`）或 `/*+ BROADCAST(s) */` |
| **SortMergeJoin (SMJ)** | **大表 ⋈ 大表**（默认兜底） | 是（双表） | 是（双表） | **最低**（外部排序可溢写磁盘） | Spark 2.3+ 默认策略（`preferSortMergeJoin=true`），支持所有等值 Join |
| **ShuffledHashJoin (SHJ)** | **大表 ⋈ 中表** | 是（双表） | **否** | **中高**（单分区建 Hash 表无法优雅溢写，倾斜易 OOM） | `/*+ SHUFFLE_HASH(t) */` 或关闭 SMJ 优先且单分区小表足够小 |

> **避坑提醒（非等值 Join）**：如果 Join 条件没有等值条件（例如 `a.ts BETWEEN b.start_ts AND b.end_ts`），以上三种都用不了，会退化成 **BroadcastNestedLoopJoin (BNLJ)** 或 **CartesianProduct（笛卡尔积）**，大表场景极易跑死！

### 面试必问：为什么小表明明只有几 MB，却没有走 BroadcastHashJoin？
背熟这 **4 个原因**：
1. **统计信息缺失或不准**：表没跑过 `ANALYZE TABLE`，或刚写完分区元数据大小未更新，CBO 以为它很大。
2. **Join 类型不支持广播该侧**：
   - `LEFT OUTER JOIN` **不能广播左表**（只能广播右表）；
   - `RIGHT OUTER JOIN` **不能广播右表**（只能广播左表）；
   - `FULL OUTER JOIN` **两边都不能广播**。
3. **过滤前大、过滤后才小**：原表 2GB，`WHERE` 过滤完只剩 3MB；静态规划阶段 Catalyst 按原表估算选了 SMJ（**解法**：开启 Spark 3.x **AQE**，运行时发现只有 3MB 自动动态切换成 BHJ，或显式加 `/*+ BROADCAST(t) */`）。
4. **参数被关闭或超阈值**：`spark.sql.autoBroadcastJoinThreshold` 被设为 `-1`，或表在内存中反序列化展开后超过阈值。

---

## 三、数仓实战：30 秒看懂 `EXPLAIN FORMATTED` 执行计划

排查慢 SQL 第一步永远是跑 `EXPLAIN FORMATTED <your_sql>`。阅读口诀：**从下往上、从缩进最深处往外读**。

重点盯住下面 **5 个核心关键字**：

```text
== Physical Plan ==
*(2) Project [city, sum_amt]
+- *(2) HashAggregate(keys=[city], functions=[sum(amt)])       <-- 全局聚合
   +- Exchange hashpartitioning(city, 200)                     <-- [信号1] Shuffle 边界！(切 Stage)
      +- *(1) HashAggregate(keys=[city], functions=[partial_sum(amt)]) <-- 局部预聚合
         +- *(1) BroadcastHashJoin [shop_id], [id], Inner      <-- [信号2] Join 策略确认
            :- *(1) FileScan parquet dw.orders [city, amt, shop_id]
            :       PartitionFilters: [dt = '2026-12-16']      <-- [信号3] 分区裁剪是否生效？
            :       PushedFilters: [IsNotNull(shop_id)]        <-- [信号4] 谓词下推是否生效？
            +- BroadcastExchange HashedRelationBroadcastMode   <-- [信号5] 小表成功广播
               +- *(0) FileScan parquet dim.shops [id]
```

**5 步速查清单**：
1. **看 `PartitionFilters` / `PushedFilters`**：有没有成功做分区裁剪和谓词下推？如果 `PartitionFilters: []` 说明全表扫了！
2. **数 `Exchange` 个数**：每出现一个 `Exchange hashpartitioning(...)` 就是一次 Shuffle（切一个 Stage）；Shuffle 越多越慢。
3. **看 Join 算子名字**：是不是预期的 `BroadcastHashJoin` / `SortMergeJoin`？如果惊现 `BroadcastNestedLoopJoin` 或 `CartesianProduct`，立刻检查 Join 条件！
4. **看有没有 `partial_` 局部聚合**：`GROUP BY` 前是否先做了 `HashAggregate(partial_...)` 预聚合压缩数据。
5. **看 `*(数字)` 星号**：带星号代表命中了 **WholeStageCodeGen**；如果某个复杂 Python UDF 导致整段没星号，说明退化成了逐行解释执行。

---

## 四、高频面试题与标准答题思路

### Q1：为什么 Spark SQL 通常比手写 RDD 代码快？
> **答题要点**：两层引擎加持——① **Catalyst** 自动完成逻辑与物理优化（谓词下推、列裁剪、Join 策略与顺序重排），而手写 RDD 是黑盒函数，Spark 无法窥探内部逻辑做下推裁剪；② **Tungsten** 提供 WholeStageCodeGen（消除虚函数调用）和堆外紧凑二进制 `UnsafeRow`（大幅降低内存占用和 GC）。

### Q2：大表 ⋈ 大表怎么优化？（除了调资源之外）
> **答题要点**：
> 1. 提前过滤 + 列裁剪，尽量缩小参与 Shuffle 的数据量；
> 2. 过滤掉 Join Key 为 `NULL` 或异常默认值（如 `-1`、`''`）的脏数据，避免倾斜；
> 3. 如果两张超大表频繁按同一个 Key（如 `user_id`）做 Join，可以建 **分桶表（Bucket Table，相同分桶数与分桶键）**，实现 **无 Shuffle 的 SortMergeJoin**；
> 4. 开启 **Spark 3.x AQE**（自动拆分倾斜分区 Skew Join、动态合并小分区）。

### Q3：`LEFT JOIN` 时把右表过滤条件写在 `ON` 里和写在 `WHERE` 里有什么区别？
> **答题要点（数仓必考）**：
> - 写在 **`ON`** 里：先过滤右表，再做左外连接，**保留左表全量行**（右表没匹配上的填 `NULL`）；
> - 写在 **`WHERE`** 里：先关联完再过滤右表字段，右表为 `NULL` 的行全被滤掉，**`LEFT JOIN` 会被 Catalyst 等价退化成 `INNER JOIN`**！

---

## 五、本讲自测清单
- [ ] 能按顺序说出 SQL → Unresolved → Analyzed → Optimized → Physical → CodeGen 5 个阶段
- [ ] 能讲清 BHJ / SMJ / SHJ 的原理、触发条件与 OOM 风险
- [ ] 能说出“小表没走 BroadcastJoin”的 4 个常见原因
- [ ] 拿到一份 `EXPLAIN FORMATTED` 能 30 秒定位分区裁剪、Shuffle 次数与 Join 策略
