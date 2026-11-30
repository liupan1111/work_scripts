# Case 7 · TP=2 local SSD KV cache benchmarks

English | [中文](README.zh-CN.md)

Compare KV cache retrieval with LMCache and YRCache using vLLM at tensor parallel size 2. Each backend runs the same four EvalScope workloads twice. The first pass fills the cache. Restart the services with the SSD data in place, then replay the workloads and verify the hit tier for each one.

## Environment and configuration

The commands use the Case 7 directory at `/workspaces/work_scripts-run/perf_test/case7-tp2-dram220-ssd1-nr_workers16` and the Python environment at `/test/venv` on host 85. Prepare the model, Python packages, two GPUs, and local SSD storage for your host. Run one backend at a time because both launchers use GPUs 0 and 1 and API port 8000.

| Setting | Where to check |
| --- | --- |
| Python environment | Activate the environment before running the services and EvalScope. The 16K script and service launchers also reference `/test/venv/bin` directly. The three single-scenario scripts use the `evalscope` command on `PATH`. Update both the references and activation command if the environment moves. |
| Model and API | Both vLLM launchers serve DeepSeek-R1-Distill-Qwen-14B as `deepseek-14b`. Match the tokenizer to that model. The default endpoint is `http://192.168.255.85:8000/v1/chat/completions`. Check `TEST_URL`, `MODEL`, and `TOKENIZER_PATH` in the 16K script and `url`, `model`, and `tokenizer_path` in the single-scenario scripts. |
| LMCache launcher | Set `LMCACHE_ROOT` and `PYTHON_BIN` in both I/O metrics wrappers to the custom LMCache 0.5.3 source tree and its interpreter. The server wrapper checks the metrics module and the Python 3.12 native extension. Match server port 5555 to `lmcache.mp.port` in the vLLM launcher. |
| LMCache cache | `lmcache/start_lmcache.sh` sets `--l1-size-gb 220`. The filesystem adapter uses 16 workers, Direct I/O, and persistence at `/test/data_disk/case7-lmcache`. |
| YRCache | `yrcache/yrcache.yaml` sets `nr_workers: 16`, `max_cpu_memory_size: 125`, and `reserve_memory_size: 15`. The local disk cache uses Direct I/O at `/test/data_disk_1/case7-yrcache:100`. The shared storage cache is disabled. |

## Clear the test cache directories

Stop any earlier benchmark instances and confirm that both paths are dedicated Case 7 cache directories. Run this cleanup once before the fill passes. Keep each backend's on-disk data between its two passes.

```bash
mkdir -p /test/data_disk/case7-lmcache /test/data_disk_1/case7-yrcache
find /test/data_disk/case7-lmcache -xdev -mindepth 1 -delete
find /test/data_disk_1/case7-yrcache -xdev -mindepth 1 -delete
```

## 1. Run the EvalScope workload

| Script in `evalscope/` | Requests | Input tokens per request | Concurrency | Configured output tokens | Seed |
| --- | ---: | ---: | ---: | ---: | ---: |
| `n64-16k-c3-prestress_test.sh` | 64 | 16,384 | 3 | 100 | 42 |
| `n2-127k-c2-prestress_test.sh` | 2 | 130,048 | 2 | 1 | 45 |
| `n4-64k-c4-prestress_test.sh` | 4 | 65,536 | 4 | 1 | 44 |
| `n8-32k-c8-prestress_test.sh` | 8 | 32,768 | 8 | 1 | 43 |

In the client terminal, wait for the models endpoint to list `deepseek-14b`. Run the four scripts in order, checking that each workload completes successfully. Use the same order, model, tokenizer, and request settings for both passes. The 16K script skips its separate warmup and cache-fill stages by default. The requests in this section also serve as the fill workload.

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

## 2. LMCache fill pass

Start the LMCache server in terminal 1 and keep it running.

```bash
source /test/venv/bin/activate
cd /workspaces/work_scripts-run/perf_test/case7-tp2-dram220-ssd1-nr_workers16
bash lmcache/start_lmcache_io_metrics.sh
```

Once the LMCache ZMQ server is listening on `127.0.0.1:5555`, start vLLM in terminal 2.

```bash
source /test/venv/bin/activate
cd /workspaces/work_scripts-run/perf_test/case7-tp2-dram220-ssd1-nr_workers16
PATH="/test/venv/bin:$PATH" bash lmcache/start_lmcache_vllm_io_metrics.sh
```

Run section 1 once. Check the successful request counts and wait for the LMCache disk writes to finish. Identify the main processes for this benchmark instance.

```bash
ps -eo pid,ppid,args --forest | grep -E '[v]llm serve|[l]mcache server'
```

Send `kill -TERM` to the confirmed vLLM PID first. After vLLM and its workers exit, send `kill -TERM` to the confirmed LMCache server PID and wait for it to exit.

## 3. LMCache SSD-hit measurement

Keep the SSD data populated in section 2. Restart LMCache and vLLM in the same order, then run section 1 again after the API is ready. Check the SSD-tier hit and miss counters and disk reads for each workload before reporting a full SSD hit.

After measuring, stop both services in the same order as in section 2 and run `deactivate` in their terminals.

## 4. YRCache fill pass

Create the metrics directory and start vLLM with `YRCacheConnector`.

```bash
source /test/venv/bin/activate
cd /workspaces/work_scripts-run/perf_test/case7-tp2-dram220-ssd1-nr_workers16
mkdir -p /test/yrcache_export
bash yrcache/start_yrcache_vllm_1_9.sh
```

The launcher starts vLLM in the background and writes `yrcache_*.log` to the case directory. Check the log and run section 1 once the API is ready. Confirm that all four workloads completed and that disk writes and checkpoints have finished.

Use the process listing from section 2 to identify this vLLM instance. Send `kill -TERM` to its main PID and wait for its workers to exit and release CPU and GPU cache memory.

## 5. YRCache SSD-hit measurement

Keep the SSD data populated in section 4. Restart vLLM with YRCache using the same launch command. Once the API is ready, use the four workloads from section 1 as the first replay after restart. Check SSD-tier hits, cache misses, and disk reads for each workload to verify full SSD hits.

After measuring, stop this vLLM instance as in section 4 and run `deactivate` in the service terminal.

## Reading the results

All four scripts append to `kv_cache_result.csv` and write detailed reports under `results/`. Record the backend, pass, and workload with the result directory and service logs. Compare average TTFT, average TPOT, output throughput, and total throughput for matching workloads with the cache tier verified. Keep generated reports, logs, and cache data out of the commit.
