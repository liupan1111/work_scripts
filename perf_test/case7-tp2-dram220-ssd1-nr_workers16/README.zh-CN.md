# Case 7 · TP=2 本地 SSD KV 缓存性能测试

[English](README.md) | 中文

使用 TP=2 的 vLLM 对比 LMCache 和 YRCache 的 KV 缓存读取性能。两个后端分别跑两轮相同的 EvalScope 压测。第一轮填充缓存，保留 SSD 数据并重启服务，第二轮重放相同请求，按每个场景核对实际命中层级。

## 环境和配置

本文以 85 机器上的 `/test/venv` 为 Python 环境，用例目录为 `/workspaces/work_scripts-run/perf_test/case7-tp2-dram220-ssd1-nr_workers16`。其他环境需准备对应的模型、Python 依赖、两张 GPU 和本地 SSD。两个后端默认共用 GPU 0、1 和 API 端口 8000，分开运行。

| 需要核对的内容 | 修改位置和说明 |
| --- | --- |
| Python 环境 | 启动服务和压测前激活 Python 环境。16K 脚本和服务启动脚本还直接引用了 `/test/venv/bin`，其余三个单场景脚本使用 `PATH` 中的 `evalscope`。环境迁移时同步调整脚本路径和激活命令。 |
| 模型和 API | 两个 vLLM 启动脚本均以 `deepseek-14b` 提供 DeepSeek-R1-Distill-Qwen-14B 服务。压测使用与服务模型匹配的 tokenizer。默认地址为 `http://192.168.255.85:8000/v1/chat/completions`。核对 16K 脚本的 `TEST_URL`、`MODEL`、`TOKENIZER_PATH`，以及单场景脚本的 `url`、`model` 和 `tokenizer_path`。 |
| LMCache 启动 | 两个 I/O metrics 包装脚本的 `LMCACHE_ROOT` 和 `PYTHON_BIN` 分别指向 LMCache 0.5.3 定制源码和对应解释器。服务端包装脚本会校验指标模块和 Python 3.12 原生扩展。服务端端口 5555 需与 vLLM 的 `lmcache.mp.port` 一致。 |
| LMCache 缓存 | `lmcache/start_lmcache.sh` 设置 `--l1-size-gb 220`。文件系统适配器配置 16 个 worker、Direct I/O 和持久化，缓存目录为 `/test/data_disk/case7-lmcache`。 |
| YRCache | `yrcache/yrcache.yaml` 设置 `nr_workers: 16`、`max_cpu_memory_size: 125`、`reserve_memory_size: 15`。本地盘缓存启用 Direct I/O，配置项为 `/test/data_disk_1/case7-yrcache:100`。共享存储缓存已关闭。 |

## 清理测试缓存目录

先停止之前的测试实例，确认以下两个路径都是 Case 7 专用缓存目录。清理在首轮预埋前执行一次。两个后端各自保留首轮落盘的数据，供重启后重放使用。

```bash
mkdir -p /test/data_disk/case7-lmcache /test/data_disk_1/case7-yrcache
find /test/data_disk/case7-lmcache -xdev -mindepth 1 -delete
find /test/data_disk_1/case7-yrcache -xdev -mindepth 1 -delete
```

## 1. 执行 EvalScope 压测

| `evalscope/` 脚本 | 请求数 | 每请求输入 tokens | 并发 | 输出 tokens 设置 | Seed |
| --- | ---: | ---: | ---: | ---: | ---: |
| `n64-16k-c3-prestress_test.sh` | 64 | 16,384 | 3 | 100 | 42 |
| `n2-127k-c2-prestress_test.sh` | 2 | 130,048 | 2 | 1 | 45 |
| `n4-64k-c4-prestress_test.sh` | 4 | 65,536 | 4 | 1 | 44 |
| `n8-32k-c8-prestress_test.sh` | 8 | 32,768 | 8 | 1 | 43 |

在压测终端确认模型列表包含 `deepseek-14b`，按下列顺序运行四个脚本，确认每个场景完成后再执行下一个。两轮保持顺序、模型、tokenizer 和请求参数一致。16K 脚本默认跳过内置预热和预埋阶段，本节的压测请求本身也用于首轮预埋。

```bash
source /test/venv/bin/activate
cd /workspaces/work_scripts-run/perf_test/case7-tp2-dram220-ssd1-nr_workers16
curl -f http://192.168.255.85:8000/v1/models

bash evalscope/n64-16k-c3-prestress_test.sh
bash evalscope/n2-127k-c2-prestress_test.sh
bash evalscope/n4-64k-c4-prestress_test.sh
bash evalscope/n8-32k-c8-prestress_test.sh

deactivate
```

## 2. LMCache 第一轮（预埋数据）

终端 1 启动 LMCache 服务并保持运行。

```bash
source /test/venv/bin/activate
cd /workspaces/work_scripts-run/perf_test/case7-tp2-dram220-ssd1-nr_workers16
bash lmcache/start_lmcache_io_metrics.sh
```

等待 LMCache 的 ZMQ 服务监听 `127.0.0.1:5555` 后，在终端 2 启动 vLLM。

```bash
source /test/venv/bin/activate
cd /workspaces/work_scripts-run/perf_test/case7-tp2-dram220-ssd1-nr_workers16
PATH="/test/venv/bin:$PATH" bash lmcache/start_lmcache_vllm_io_metrics.sh
```

执行一遍第 1 节。核对成功请求数，等待 LMCache 数据落盘后，查找本次测试的主进程。

```bash
ps -eo pid,ppid,args --forest | grep -E '[v]llm serve|[l]mcache server'
```

先对本次 vLLM 主进程的 PID 执行 `kill -TERM`。等 vLLM 和它的 worker 退出，再对本次 LMCache 服务的 PID 执行 `kill -TERM`，等待进程退出。

## 3. LMCache 第二轮（SSD 层命中测试）

保留第 2 节预埋的盘数据。按第 2 节的顺序重新启动 LMCache 和 vLLM，待 API 就绪后，再执行一遍第 1 节。结合每个场景的 SSD 层命中、miss 和读盘指标，确认是否达到全 SSD 命中。

测试结束后，按第 2 节的顺序停止两个服务，并在各自的终端执行 `deactivate`。

## 4. YRCache 第一轮（预埋数据）

创建指标目录并通过 `YRCacheConnector` 启动 vLLM。

```bash
source /test/venv/bin/activate
cd /workspaces/work_scripts-run/perf_test/case7-tp2-dram220-ssd1-nr_workers16
mkdir -p /test/yrcache_export
bash yrcache/start_yrcache_vllm_1_9.sh
```

启动脚本在后台运行 vLLM，日志写到用例目录下的 `yrcache_*.log`。检查日志，待 API 就绪后执行一遍第 1 节。确认四个场景执行成功，并等待 SSD 写入和 checkpoint 完成。

通过第 2 节的进程查询命令核对本次 vLLM 实例，对其主进程 PID 执行 `kill -TERM`，等待 worker 退出并释放显存和内存中的缓存。

## 5. YRCache 第二轮（全 SSD 命中测试）

保留第 4 节预埋的 SSD 数据，按同一启动命令重新启动集成 YRCache 的 vLLM。待 API 就绪后，直接执行第 1 节的四个压测场景，以重启后的首次重放为正式测试。结合各场景的 SSD 层命中、缓存未命中和读盘指标，验证是否达到全 SSD 命中。

测试结束后，按第 4 节的方法停止本次 vLLM 实例，并在服务终端执行 `deactivate`。

## 结果记录

四个脚本均会追加写入 `kv_cache_result.csv`，详细报告保存在 `results/`。记录每次运行的后端、轮次、场景及对应的结果目录和服务日志。对比相同场景的平均 TTFT、平均 TPOT、输出吞吐和总吞吐，并注明实测命中层级。提交时排除生成的报告、运行日志和缓存数据。
