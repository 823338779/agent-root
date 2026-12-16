# Spark 面试与实战学习路线（数仓 / 数据平台开发向）

本目录面向**数据仓库开发**与**数据平台开发**岗位，聚焦 Spark SQL、执行计划、Shuffle、内存与 OOM 排查、AQE 调优、平台网关与集群调度等高频考点。

## 学习目录

| 讲次 | 主题 | 笔记 / 可视化 | 状态 |
| :--- | :--- | :--- | :--- |
| 辅助图 | Spark 分布式全栈架构交互图（集群 × Stage × RDD × Shuffle） | [spark-architecture.html](./spark-architecture.html) | 已完成 |
| 第 1 讲 | 核心架构、执行链路与平台部署模式 | [01-architecture-and-execution.md](./01-architecture-and-execution.md) · [互动图解](./01-architecture-visual.html) | 已完成 |
| 第 2 讲 | Spark SQL、Catalyst / Tungsten 与 Join 策略（含 `EXPLAIN` 解读） | [02-spark-sql-catalyst-join.md](./02-spark-sql-catalyst-join.md) | 已完成 |
| 第 3 讲 | Shuffle 机制、溢写与 External Shuffle Service | [03-shuffle-and-io.md](./03-shuffle-and-io.md) | 学习中 |
| 第 4 讲 | 内存模型（Unified Memory）与 OOM 排查实战 | `04-memory-and-oom.md` | 待开始 |
| 第 5 讲 | AQE 与数仓高频调优（数据倾斜 / 小文件 / 资源配比） | `05-aqe-and-tuning.md` | 待开始 |
| 第 6 讲 | 线上故障复盘、Spark UI 与湖仓集成 | [06-troubleshooting-and-lakehouse.md](./06-troubleshooting-and-lakehouse.md) | 学习中 |
