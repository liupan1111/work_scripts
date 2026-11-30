# Case 6 · 220G-DRAM · LMCache and YRCache full DRAM-hit benchmark with disk KV caching disabled

English | [中文](README.zh-CN.md)

Compare mean time to first token (TTFT) and total throughput when **64 requests with 16K-token inputs run at concurrency 3 and all input KV is retrieved from backend DRAM**. Test one backend at a time. The first pass fills the cache. The second replays the same requests against **the same running services**.

## Workload and configuration

| Setting | LMCache | YRCache |
| --- | --- | --- |
| EvalScope workload | 64 distinct requests, 16,384 input and 100 output tokens each, concurrency 3, seed 42 | Same |
| Model | DeepSeek-R1-Distill-Qwen-14B, BF16, GPU 0, TP=1, served as `deepseek-14b` | Same |
| Host cache | 220 GiB L1, LRU, eviction triggered at 95% (209 GiB) | 232 GiB limit, 12 GiB reserved, 220 GiB available to the LRU |
| Chunk size | 256 tokens | 256 tokens |
| Local disk KV cache | Disabled (no L2 adapter). | `enable_local_disk_cache: false` and `enable_shared_storage_cache: false` |
| Workers | Local disk I/O workers: N/A | `nr_workers=16` storage workers |
| Placement and vLLM prefix caching | LMCache is bound to NUMA node 0. vLLM prefix caching uses the 0.24.0 default (on). | The launcher sets no NUMA binding and explicitly disables vLLM prefix caching. |

Each prompt contains 64 complete chunks. At 192 KiB of KV per token for this model, the 64 prompts contain **1,048,576 tokens, or approximately 192 GiB of KV**. The theoretical total including 100 output tokens per request is 193.17 GiB. Count only replayed input KV when checking the hit rate. The model generates the output tokens during each pass.

## Prepare

The reference setup uses Python 3.12, vLLM 0.24.0, EvalScope 1.10.0, LMCache 0.5.3 with custom I/O metrics, and YRCache 1.9.0 (build `a10a938-dirty`). The reference YRCache wheel has SHA-256 `1c05572b5882529e046795d44ede33e1cc78ab1860ff026214d357e0d65b418c`. Use the same model and tokenizer for both backends. Check these settings when moving to a different host.

| Item | Files and settings |
| --- | --- |
| Model and Python environment | Both vLLM launchers and `evalscope/n64-16k-c3-prestress_test.sh` contain host-specific paths. Match the model, tokenizer, `/test/venv`, and client endpoint. The commands below run on the inference host. |
| LMCache dependencies | Both `lmcache/*io_metrics.sh` wrappers use the custom source tree at `LMCACHE_ROOT`. The server wrapper also checks for the compiled Python 3.12 `lmcache_fs` extension. Check the `numactl` path in `lmcache/start_lmcache.sh` and allow enough memory on NUMA node 0 for the 220 GiB L1 allocation. |

### Set the case directory

Run the following in each terminal. Adjust the first line to your checkout.

```bash
cd /workspaces/work_scripts-run/perf_test/case6-dram220-n64-16k-c3-nr_workers16-no_ssd
source /test/venv/bin/activate
CASE=$PWD
```

Stop any previous test instance and check that GPU 0 and port 8000 are free. Start each backend with an empty DRAM cache.

## LMCache

**1. Start the services.** Start LMCache in terminal A.

```bash
bash lmcache/start_lmcache_io_metrics.sh
```

Once terminal A reports that ZMQ is listening on port 5555, start vLLM in terminal B.

```bash
bash lmcache/start_lmcache_vllm_io_metrics.sh
```

**2. Fill the DRAM cache.** In terminal C, switch to the results directory and check that the model is ready.

```bash
mkdir -p /workspaces/LMCache-result
cd /workspaces/LMCache-result
curl -fsS http://127.0.0.1:8000/v1/models
```

When the model list includes `deepseek-14b`, run the workload once.

```bash
bash "$CASE/evalscope/n64-16k-c3-prestress_test.sh"
```

**3. Measure DRAM hits.** Wait for all 64 requests to succeed and for the backend to finish storing the KV in DRAM. Keep LMCache and vLLM running. In the same directory in terminal C, run the workload a second time.

```bash
bash "$CASE/evalscope/n64-16k-c3-prestress_test.sh"
```

After the second pass, press Ctrl+C in terminal B to stop vLLM, then Ctrl+C in terminal A to stop LMCache.

## YRCache

**1. Start the service.** Once LMCache has released GPU 0 and port 8000, run the following in a terminal where you completed the preparation steps. The launcher starts vLLM in the background and writes `yrcache_*.log` in the current directory.

```bash
mkdir -p /test/yrcache_export /workspaces/YRCache-result
cd /workspaces/YRCache-result
bash "$CASE/yrcache/start_yrcache_vllm_1_9.sh"
```

**2. Fill the DRAM cache.** In the same terminal, check that the model is ready.

```bash
curl -fsS http://127.0.0.1:8000/v1/models
```

When the model list includes `deepseek-14b`, run the workload once.

```bash
bash "$CASE/evalscope/n64-16k-c3-prestress_test.sh"
```

**3. Measure DRAM hits.** Wait for all 64 requests to succeed and for the backend to finish storing the KV in DRAM. Keep YRCache and vLLM running and run the workload a second time from the same directory.

```bash
bash "$CASE/evalscope/n64-16k-c3-prestress_test.sh"
```

After the second pass, stop the vLLM main process started for this run.

## Read the results

Each pass creates a timestamped directory under the backend’s `results/` directory and appends a row to `kv_cache_result.csv`. Compare mean TTFT (ms) and total throughput (tok/s) from the **second pass** of each backend.
