# Case 5 · 220G-DRAM · LMCache and YRCache full DRAM-hit benchmark

English | [中文](README.zh-CN.md)

Compare mean time to first token (TTFT) and total throughput when **64 requests with 16K-token inputs run at concurrency 3 and all input KV is retrieved from backend DRAM**. Test one backend at a time. The first pass fills the cache. The second replays the same requests against **the same running services**.

## Workload and configuration

| Setting | LMCache | YRCache |
| --- | --- | --- |
| EvalScope workload | 64 distinct requests, 16,384 input and 100 output tokens each, concurrency 3, seed 42 | Same |
| Model | DeepSeek-R1-Distill-Qwen-14B, BF16, GPU 0, TP=1, served as `deepseek-14b` | Same |
| Host cache | 220 GiB L1, LRU, eviction triggered at 95% (209 GiB) | 232 GiB limit, 12 GiB reserved, 220 GiB available to the LRU |
| Chunk size / local disk I/O workers | 256 tokens / `fs_native.num_workers=16` | 256 tokens / `nr_workers=16` |
| Other settings affecting comparison | Local disk enabled, Direct I/O; LMCache server bound to NUMA node 0; vLLM uses the 0.24.0 prefix caching default (on) | Local disk enabled, Direct I/O, 10 data files; shared storage disabled; launcher has no NUMA binding; vLLM prefix caching explicitly disabled |

Each prompt contains 64 complete chunks. At 192 KiB of KV per token for this model, the 64 prompts contain **1,048,576 tokens, or approximately 192 GiB of KV**. The theoretical total including 100 output tokens per request is 193.17 GiB. Count only replayed input KV when checking the hit rate. The model generates the output tokens during each pass.

## Prepare

The reference setup uses Python 3.12, vLLM 0.24.0, EvalScope 1.10.0, LMCache 0.5.3 with custom I/O metrics, and YRCache 1.9.0 (the Nov 30 engine log reports `a10a938-dirty`). The reference YRCache wheel has SHA-256 `1c05572b5882529e046795d44ede33e1cc78ab1860ff026214d357e0d65b418c`. Use the same model and tokenizer for both backends. Check these settings when moving to a different host.

| Item | Files and settings |
| --- | --- |
| Model and Python environment | Both vLLM launchers and `evalscope/n64-16k-c3-prestress_test.sh` contain host-specific paths. Match the model, tokenizer, `/test/venv`, and client endpoint. The commands below run on the inference host. |
| LMCache dependencies | `LMCACHE_ROOT` in both `lmcache/*io_metrics.sh` wrappers points to the custom source tree and compiled Python 3.12 extension. Check the `numactl` executable, NUMA node, and disk directory in `lmcache/start_lmcache.sh`. Node 0 needs enough memory for L1. |
| YRCache local disk | Set `local_disks` in `yrcache/yrcache.yaml` to the dedicated cache directory. The `:100` suffix is a disk percentage. Check the effective path in the YRCache startup log. The workload uses a local, single-node backend. |

### Prepare the test directories

Run the following in each terminal. Adjust the first line to your checkout.

```bash
cd /workspaces/work_scripts-run/perf_test/case5-dram220-n64-16k-c3-nr_workers16
source /test/venv/bin/activate
CASE=$PWD
```

Stop any previous test instance and check that GPU 0 and port 8000 are free. Before the first fill, confirm both test disks are mounted and the command below succeeds with no entries listed. If it lists old data, move those entries out of the corresponding Case 5 cache directory.

```bash
mountpoint -q /test/data_disk && mountpoint -q /test/data_disk_1 &&
  mkdir -p /test/data_disk/case5-lmcache /test/data_disk_1/case5-yrcache &&
  find /test/data_disk/case5-lmcache /test/data_disk_1/case5-yrcache -mindepth 1 -maxdepth 1 -print
```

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

**3. Measure DRAM hits.** Wait for all 64 requests to succeed and for cache writes to finish. Keep LMCache and vLLM running. In the same directory in terminal C, run the workload a second time.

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

**3. Measure DRAM hits.** Wait for all 64 requests to succeed and for cache writes to finish. Keep YRCache and vLLM running and run the workload a second time from the same directory.

```bash
bash "$CASE/evalscope/n64-16k-c3-prestress_test.sh"
```

After the second pass, stop the vLLM main process started for this run.

## Read the results

Each pass creates a timestamped directory under the backend’s `results/` directory and appends a row to `kv_cache_result.csv`. Compare mean TTFT (ms) and total throughput (tok/s) from the **second pass** of each backend.
