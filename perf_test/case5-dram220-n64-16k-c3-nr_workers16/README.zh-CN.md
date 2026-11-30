# Case 5 · 220G-DRAM · LMCache 与 YRCache 全内存命中测试

[English](README.md) | 中文

比较 **64 个 16K 输入请求、并发 3、输入 KV 全部从后端 DRAM 取回**时的平均首 token 延迟（TTFT）和总吞吐量。每个后端单独跑两轮。第一轮填充缓存，第二轮在**同一组持续运行的服务**上重放相同请求。

## 负载和配置

| 参数 | LMCache | YRCache |
| --- | --- | --- |
| EvalScope 负载 | 64 个不同请求，每个输入 16,384、输出 100 tokens，并发 3，seed 42 | 相同 |
| 模型 | DeepSeek-R1-Distill-Qwen-14B，BF16，GPU 0，TP=1，服务名 `deepseek-14b` | 相同 |
| 内存缓存 | L1 220 GiB，LRU，95% 水位触发驱逐（209 GiB） | 内存上限 232 GiB，预留 12 GiB，LRU 可用 220 GiB |
| chunk / 本地盘 I/O worker | 256 tokens / `fs_native.num_workers=16` | 256 tokens / `nr_workers=16` |
| 其他影响对比的设置 | 本地盘启用，Direct I/O；LMCache 服务绑定 NUMA 0；vLLM 前缀缓存沿用 0.24.0 默认值（开） | 本地盘启用，Direct I/O，10 个数据文件；共享存储关闭；启动脚本未绑定 NUMA；vLLM 前缀缓存显式关闭 |

每个输入正好有 64 个完整 chunk。按此模型每 token 的 KV 为 192 KiB 估算，64 个输入共 **1,048,576 tokens，约 192 GiB**。计入 100 个输出 token 后的理论总量约 193.17 GiB。全命中验收只统计重放请求的输入 KV，输出由模型当轮生成。

## 准备

参考环境为 Python 3.12、vLLM 0.24.0、EvalScope 1.10.0、带 I/O 指标的 LMCache 0.5.3，以及 YRCache 1.9.0（11 月 30 日的引擎日志标记为 `a10a938-dirty`）。该次 YRCache wheel 的 SHA-256 为 `1c05572b5882529e046795d44ede33e1cc78ab1860ff026214d357e0d65b418c`。两端使用同一模型和 tokenizer。换机时核对以下位置。

| 项目 | 文件及设置 |
| --- | --- |
| 模型和 Python 环境 | 两个 vLLM 启动脚本和 `evalscope/n64-16k-c3-prestress_test.sh` 使用本机绝对路径。对齐模型、tokenizer、`/test/venv` 和客户端地址。下例在推理服务器上运行。 |
| LMCache 依赖 | 两个 `lmcache/*io_metrics.sh` 中的 `LMCACHE_ROOT` 指向定制源码树和已编译的 Python 3.12 扩展；`lmcache/start_lmcache.sh` 中的 `numactl`、NUMA 节点和本地盘目录须可用。节点 0 需要足够内存分配 L1。 |
| YRCache 本地盘 | `yrcache/yrcache.yaml` 的 `local_disks` 指向用例专用目录，路径末尾的 `:100` 表示磁盘比例。本用例使用单机本地缓存，检查 YRCache 启动日志中的生效路径。 |

### 准备测试目录

在每个测试终端执行以下命令。仓库检出位置不同时，调整第一行。

```bash
cd /workspaces/work_scripts-run/perf_test/case5-dram220-n64-16k-c3-nr_workers16
source /test/venv/bin/activate
CASE=$PWD
```

先停止旧测试服务，确认 GPU 0 和端口 8000 空闲。首次填充前，确认两块测试盘已挂载，以下命令执行成功且未列出文件。如果列出旧数据，先将其移出对应的 Case 5 缓存目录。

```bash
mountpoint -q /test/data_disk && mountpoint -q /test/data_disk_1 &&
  mkdir -p /test/data_disk/case5-lmcache /test/data_disk_1/case5-yrcache &&
  find /test/data_disk/case5-lmcache /test/data_disk_1/case5-yrcache -mindepth 1 -maxdepth 1 -print
```

## LMCache

**1. 启动服务。** 在终端 A 启动 LMCache。

```bash
bash lmcache/start_lmcache_io_metrics.sh
```

等终端 A 显示 ZMQ 已监听 5555，在终端 B 启动 vLLM。

```bash
bash lmcache/start_lmcache_vllm_io_metrics.sh
```

**2. 第一轮：填充内存缓存。** 在终端 C 进入结果目录，检查模型是否就绪。

```bash
mkdir -p /workspaces/LMCache-result
cd /workspaces/LMCache-result
curl -fsS http://127.0.0.1:8000/v1/models
```

模型列表出现 `deepseek-14b` 后，执行一次压测。

```bash
bash "$CASE/evalscope/n64-16k-c3-prestress_test.sh"
```

**3. 第二轮：测量内存命中性能。** 确认第一轮 64 个请求全部成功、缓存写入完成。保持 LMCache 和 vLLM 运行，在终端 C 原目录再执行一次。

```bash
bash "$CASE/evalscope/n64-16k-c3-prestress_test.sh"
```

第二轮结束后，先在终端 B 按 Ctrl+C 停止 vLLM，再在终端 A 按 Ctrl+C 停止 LMCache。

## YRCache

**1. 启动服务。** 等 LMCache 释放 GPU 0 和端口 8000 后，在已完成准备步骤的终端执行。脚本在后台启动 vLLM，日志写入当前目录的 `yrcache_*.log`。

```bash
mkdir -p /test/yrcache_export /workspaces/YRCache-result
cd /workspaces/YRCache-result
bash "$CASE/yrcache/start_yrcache_vllm_1_9.sh"
```

**2. 第一轮：填充内存缓存。** 在同一终端检查模型是否就绪。

```bash
curl -fsS http://127.0.0.1:8000/v1/models
```

模型列表出现 `deepseek-14b` 后，执行一次压测。

```bash
bash "$CASE/evalscope/n64-16k-c3-prestress_test.sh"
```

**3. 第二轮：测量内存命中性能。** 确认第一轮 64 个请求全部成功、缓存写入完成。保持 YRCache 和 vLLM 运行，在原目录再执行一次。

```bash
bash "$CASE/evalscope/n64-16k-c3-prestress_test.sh"
```

第二轮结束后，停止本次启动的 vLLM 主进程。

## 查看结果

每轮会在对应后端的 `results/` 下生成带时间戳的目录，并向 `kv_cache_result.csv` 追加一行。两端都取本次**第二轮**的平均 TTFT（ms）和总吞吐量（tok/s）进行比较。
