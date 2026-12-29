# Flink 面试与实战学习路线（数仓 / 数据平台开发向）

本目录面向**数据仓库开发**与**数据平台开发**岗位，聚焦 Flink 实时计算架构、Watermark 与窗口、State/Checkpoint 与 Exactly-Once、Flink SQL 与 CDC 实时入湖、反压与性能调优，以及线上故障排查。

## 学习目录

| 讲次 | 主题 | 数仓 / 平台岗位高频考点 | 笔记 / 可视化 | 状态 |
| :--- | :--- | :--- | :--- | :--- |
| 辅助图 | Flink 生产级全栈架构交互图（JM × TM × Slot × Thread × 算子链 × 流式 Shuffle） | 控制面 + 逻辑算子链 + 物理集群 5 层嵌套 + 本机/跨机 Shuffle + 增量 CP | [flink-full-architecture.html](./flink-full-architecture.html) | 已完成 |
| 第 1 讲 | 核心架构、执行模型与部署模式 | JobManager / TaskManager / Slot、Operator Chain、部署模式、on K8s、并行计算与 KeyGroup | [01-architecture-and-deployment.md](./01-architecture-and-deployment.md) · [互动图解](./01-architecture-visual.html) | 已完成 |
| 第 2 讲 | 时间语义、Watermark 与窗口机制 | Event Time vs Processing Time、Watermark 乱序传播与多流对齐、滑动/滚动/会话窗口、迟到数据兜底 | `02-time-watermark-window.md` | 待开始 |
| 第 3 讲 | State、Checkpoint 与 Exactly-Once | Keyed/Operator State、RocksDB 状态后端与增量 CP、Chandy-Lamporte Barrier（对齐/非对齐）、端到端 2PC | [Checkpoint 三条信号路径](./03-checkpoint-signals.html) · [Doris 与 Hive 两阶段提交](./03-checkpoint-2pc.html) · `03-state-checkpoint-exactly-once.md` | 进行中 |
| 第 4 讲 | Flink SQL、实时 Join 与 CDC 入湖 | 流表二象性（Changelog）、Regular / Interval / Lookup Join、State TTL、Flink CDC → Iceberg/Paimon/Doris | `04-flink-sql-join-cdc.md` | 待开始 |
| 第 5 讲 | 反压（Backpressure）、倾斜与调优 | Web UI 反压定位、MiniBatch / LocalGlobal / SplitDistinct、RocksDB 内存调优与热点打散 | `05-backpressure-and-tuning.md` | 待开始 |
| 第 6 讲 | 线上故障复盘 & 实时平台高频 QA | Checkpoint 超时失败、RocksDB 堆外 OOM、Savepoint 升级兼容、Spark vs Flink 流批一体选型 | `06-troubleshooting-and-qa.md` | 待开始 |
