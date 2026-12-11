#!/usr/bin/env bash
# 统一压测入口。先用 bash run.sh --dry-run 查看本次配置。
set -Eeuo pipefail

# 默认执行的 Case 编号，按从左到右的顺序运行。
CASES_TO_RUN=(1 2 3 4 5 6 7 8 9 10)

# 同一实例上两轮 EvalScope 负载之间的静默时间。
readonly PHASE_GAP_SECONDS=90

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
BATCH_TIME=$(date '+%Y_%m_%d_%H_%M')

# 机器配置（环境变量可覆盖）。缓存盘须填挂载点，缓存子目录由脚本分配。
VENV=${VENV:-/test/venv}
MODEL_DIR=${MODEL_DIR:-/workspaces/modelscope-yrcache/modelscope/deepseek-ai/DeepSeek-R1-Distill-Qwen-14B}
MODEL_NAME=${MODEL_NAME:-deepseek-14b}

# 全局登记盘号与挂载点，可用 DISK_0、DISK_1 覆盖对应路径。
DISK_MOUNTS=(
    [0]="${DISK_0:-/test/data_disk}"
    [1]="${DISK_1:-/test/data_disk_1}"
)
RESULT_PARENT=${RESULT_PARENT:-/tmp}

# 单卡 LMCache 服务通过 numactl 将 CPU 和内存分配绑定到 NUMA 节点 0。
NUMACTL_BIN=${NUMACTL_BIN:-/test/workdir/.tools/usr/bin/numactl}

API_PORT=${API_PORT:-8000}
BASE_URL="http://127.0.0.1:$API_PORT"

# 分隔同一实例上的相邻负载，便于按时间分析日志和指标。
wait_between_phases() {
    begin_step "${1}到${2}间隔${PHASE_GAP_SECONDS}秒"
    sleep "$PHASE_GAP_SECONDS"
}

# ==================== EvalScope 业务类型 ====================
# 各 Case 通过 run_evalscope <阶段> <业务模型> 指定本轮负载。

# 公共参数：使用指定 venv、模型和 tokenizer，向本机 vLLM 发送流式随机请求。
evalscope_base() {
    EVAL_CMD=("$PYTHON" "$VENV/bin/evalscope" perf
        --url "$BASE_URL/v1/chat/completions" --api openai --model "$MODEL_NAME"
        --dataset random --tokenizer-path "$MODEL_DIR" --stream --no-test-connection)
}

# evalscope_1：重放相同的完整输入，用于验证输入 KV 全命中。
evalscope_1() {
    local phase=$1 out_dir=$2
    case $phase in
        fill|measure) ;;
        *) die "evalscope_1 不支持阶段：$phase" ;;
    esac
    evalscope_base
    EVAL_CMD+=(--number "$REQUESTS" --parallel "$CONCURRENCY" --seed "$SEED"
        --min-prompt-length "$INPUT_TOKENS" --max-prompt-length "$INPUT_TOKENS"
        --min-tokens "$OUTPUT_TOKENS" --max-tokens "$OUTPUT_TOKENS" --outputs-dir "$out_dir")
}

# evalscope_2：重放相同前缀并更换后缀，目标是让约 60% 的输入 token 命中缓存。
evalscope_2() {
    local phase=$1 out_dir=$2 offset prefix tail
    case $phase in
        fill)    offset=0 ;;
        measure) offset=$REPLAY_OFFSET ;;
        *) die "evalscope_2 不支持阶段：$phase" ;;
    esac
    prefix=$((INPUT_TOKENS * TARGET_PERCENT / 100 / CHUNK_SIZE * CHUNK_SIZE))
    tail=$((INPUT_TOKENS - prefix))
    evalscope_base
    EVAL_CMD+=(--min-tokens "$MIN_OUTPUT_TOKENS" --max-tokens "$OUTPUT_TOKENS"
        --outputs-dir "$out_dir" --parallel "$CONCURRENCY" --number "$REQUESTS" --seed "$SEED"
        --dataset-offset "$offset" --prefix-length "$prefix" --prefix-count "$REQUESTS"
        --min-prompt-length "$tail" --max-prompt-length "$((tail + TAIL_EXTRA))")
}

# 按本档冲刷参数构造 EvalScope 命令。
build_flush_command() {
    local out_dir=$1 count=$2 parallel=$3 min_input=$4 max_input=$5
    local min_output=$6 max_output=$7 seed=$8 offset=$9
    evalscope_base
    EVAL_CMD+=(--min-tokens "$min_output" --max-tokens "$max_output"
        --outputs-dir "$out_dir" --parallel "$parallel" --number "$count" --seed "$seed"
        --dataset-offset "$offset" --min-prompt-length "$min_input" --max-prompt-length "$max_input")
}

# 冲刷入口默认构造命令。验收时由第三个参数指定检查函数，读取同一行。
# evalscope_3（flush）：10 个独立请求，累计输入 81,920 token，冲刷 GPU KV 缓存。
evalscope_3() {
    local -a FLUSH_ROW=(
        # 请求数  并发  最小输入  最大输入  最小输出  最大输出  seed  数据偏移
          10      10    8192      8192      160       200       1234  0
    )
    local use_row=${3:-build_flush_command}
    [[ $1 == flush ]] || die "evalscope_3 不支持阶段：$1"
    "$use_row" "$2" "${FLUSH_ROW[@]}"
}

# evalscope_4（flush）：44 个独立请求，累计输入 360,448 token，冲刷 GPU KV 缓存。
evalscope_4() {
    local -a FLUSH_ROW=(
        # 请求数  并发  最小输入  最大输入  最小输出  最大输出  seed  数据偏移
          44      10    8192      8192      160       200       1234  0
    )
    local use_row=${3:-build_flush_command}
    [[ $1 == flush ]] || die "evalscope_4 不支持阶段：$1"
    "$use_row" "$2" "${FLUSH_ROW[@]}"
}

# ==================== Case 1 开始 ====================
# 本地 SSD 全命中：填充缓存，保盘重启，重放同一批请求。
run_case_1() {
    local -a CASE_ROWS=(
        # ID  LM_GiB  YR上限  YR预留  LM盘worker  YRworker  TP  请求数  输入   输出  并发  seed  GPU  LM盘  YR盘
         '1   100     112     12      8           16        1   64      16384  100   3     42    [0]  [0]   [1]'
    )
    local CHUNK_SIZE=256
    local CASE_ID DRAM_GIB YR_MAX_GIB YR_RESERVE_GIB LM_WORKERS YR_WORKERS
    local TP REQUESTS INPUT_TOKENS OUTPUT_TOKENS CONCURRENCY SEED CASE_GPU_IDS LM_DISK_IDS YR_DISK_IDS

    load_replay_case "${CASE_ROWS[0]}"
    [[ $CASE_ID == "$1" ]] || die "Case $1 的参数表编号为 $CASE_ID"
    run_backends case_1_steps
}

# 在当前后端执行 Case 1。校验和预览共用同一份配置。
case_1_steps() {
    local backend=$1 mode=$2
    local fill_profile=evalscope_1
    local measure_profile=evalscope_1

    select_case_backend "$backend"
    if [[ -n ${MEASURE_SOURCE:-} ]]; then
        load_measure_source "$backend"
    fi
    case $mode in
        validate) return 0 ;;
        preview)  preview_ssd_replay "$backend" "$fill_profile" "$measure_profile"; return ;;
        run)      ;;
        *)        die "未知执行模式：$mode" ;;
    esac

    local log_file offset KV_BYTES_PER_TOKEN replay_bytes
    prepare_case_backend "$backend"
    mkdir -p -- "$BACKEND_DIR/measure"

    if [[ -z ${MEASURE_SOURCE:-} ]]; then
        mkdir -p -- "$BACKEND_DIR/fill"
        # fill（填充轮）：从空缓存开始，验收模式下等写盘完成再停服务。
        begin_step 启动填充实例; start_services "$backend" fill
        if (( verify )); then
            begin_step 计算填充轮KV大小; KV_BYTES_PER_TOKEN=$(kv_bytes_per_token fill)
        fi
        begin_step 填充; run_evalscope fill "$fill_profile"
        if (( verify )); then
            begin_step 核对填充轮请求; check_replay_requests fill
            begin_step 等待持久化; wait_for_persistence "$backend"
        fi
        begin_step 停止填充实例; stop_services
    fi

    # measure（测量轮）：复用填充轮的 SSD 缓存目录，重放同一批请求。验收模式下核对本地盘命中。
    begin_step 启动测量实例; start_services "$backend" measure
    if (( verify )); then
        begin_step 核对正式轮KV大小; replay_bytes=$(kv_bytes_per_token measure "${SOURCE_KV_DTYPE:-}")
        if [[ -n ${MEASURE_SOURCE:-} ]]; then KV_BYTES_PER_TOKEN=$SOURCE_KV_BYTES; fi
        [[ $replay_bytes == "$KV_BYTES_PER_TOKEN" ]] || die "两轮的 KV 字节数不同：$KV_BYTES_PER_TOKEN → $replay_bytes"
        log_file="$BACKEND_DIR/logs/measure.vllm.log"
        offset=$(stat -c %s -- "$log_file") || offset=
        begin_step 采集测量前指标; snapshot_metrics measure before
    fi
    begin_step 正式测量; run_evalscope measure "$measure_profile"
    if (( verify )); then
        begin_step 采集测量后指标; snapshot_metrics measure after
        begin_step 截取测量轮日志
        # 缺少测量时段日志时留空，由需要日志的检查记录未验证。
        if [[ -z $offset ]] || ! tail -c "+$((offset + 1))" -- "$log_file" > "$BACKEND_DIR/measure/backend.log"; then
            : > "$BACKEND_DIR/measure/backend.log"
        fi
    fi
    begin_step 汇总正式轮性能; summarize_performance measure
    begin_step 停止测量实例; stop_services
    if (( verify )); then
        begin_step 核对重放请求; check_replay_requests measure fill
        begin_step 检查本地盘全命中; check_local_disk_hits "$backend" measure
    fi
}

# ==================== Case 1 结束 ====================

# ==================== Case 2 开始 ====================
# 本地 SSD 全命中：填充缓存，保盘重启，重放同一批请求。
run_case_2() {
    local -a CASE_ROWS=(
        # ID  LM_GiB  YR上限  YR预留  LM盘worker  YRworker  TP  请求数  输入   输出  并发  seed  GPU  LM盘  YR盘
         '2   220     232     12      8           16        1   64      16384  100   3     42    [0]    [0]   [1]'
    )
    local CHUNK_SIZE=256
    local CASE_ID DRAM_GIB YR_MAX_GIB YR_RESERVE_GIB LM_WORKERS YR_WORKERS
    local TP REQUESTS INPUT_TOKENS OUTPUT_TOKENS CONCURRENCY SEED CASE_GPU_IDS LM_DISK_IDS YR_DISK_IDS

    load_replay_case "${CASE_ROWS[0]}"
    [[ $CASE_ID == "$1" ]] || die "Case $1 的参数表编号为 $CASE_ID"
    run_backends case_2_steps
}

# 在当前后端执行 Case 2。校验和预览共用同一份配置。
case_2_steps() {
    local backend=$1 mode=$2
    local fill_profile=evalscope_1
    local measure_profile=evalscope_1

    select_case_backend "$backend"
    if [[ -n ${MEASURE_SOURCE:-} ]]; then
        load_measure_source "$backend"
    fi
    case $mode in
        validate) return 0 ;;
        preview)  preview_ssd_replay "$backend" "$fill_profile" "$measure_profile"; return ;;
        run)      ;;
        *)        die "未知执行模式：$mode" ;;
    esac

    local log_file offset KV_BYTES_PER_TOKEN replay_bytes
    prepare_case_backend "$backend"
    mkdir -p -- "$BACKEND_DIR/measure"

    if [[ -z ${MEASURE_SOURCE:-} ]]; then
        mkdir -p -- "$BACKEND_DIR/fill"
        # fill（填充轮）：从空缓存开始，验收模式下等写盘完成再停服务。
        begin_step 启动填充实例; start_services "$backend" fill
        if (( verify )); then
            begin_step 计算填充轮KV大小; KV_BYTES_PER_TOKEN=$(kv_bytes_per_token fill)
            begin_step 记录填充前指标; snapshot_metrics fill before
            snapshot_yr_eviction "$backend" before
        fi
        begin_step 填充; run_evalscope fill "$fill_profile"
        if (( verify )); then
            begin_step 核对填充轮请求; check_replay_requests fill
            begin_step 等待持久化; wait_for_persistence "$backend"
            begin_step 核对填充期内存淘汰; check_fill_eviction "$backend"
        fi
        begin_step 停止填充实例; stop_services
    fi

    # measure（测量轮）：复用填充轮的 SSD 缓存目录，重放同一批请求。验收模式下核对本地盘命中。
    begin_step 启动测量实例; start_services "$backend" measure
    if (( verify )); then
        begin_step 核对正式轮KV大小; replay_bytes=$(kv_bytes_per_token measure "${SOURCE_KV_DTYPE:-}")
        if [[ -n ${MEASURE_SOURCE:-} ]]; then KV_BYTES_PER_TOKEN=$SOURCE_KV_BYTES; fi
        [[ $replay_bytes == "$KV_BYTES_PER_TOKEN" ]] || die "两轮的 KV 字节数不同：$KV_BYTES_PER_TOKEN → $replay_bytes"
        log_file="$BACKEND_DIR/logs/measure.vllm.log"
        offset=$(stat -c %s -- "$log_file") || offset=
        begin_step 采集测量前指标; snapshot_metrics measure before
    fi
    begin_step 正式测量; run_evalscope measure "$measure_profile"
    if (( verify )); then
        begin_step 采集测量后指标; snapshot_metrics measure after
        begin_step 截取测量轮日志
        # 缺少测量时段日志时留空，由需要日志的检查记录未验证。
        if [[ -z $offset ]] || ! tail -c "+$((offset + 1))" -- "$log_file" > "$BACKEND_DIR/measure/backend.log"; then
            : > "$BACKEND_DIR/measure/backend.log"
        fi
    fi
    begin_step 汇总正式轮性能; summarize_performance measure
    begin_step 停止测量实例; stop_services
    if (( verify )); then
        begin_step 核对重放请求; check_replay_requests measure fill
        begin_step 检查本地盘全命中; check_local_disk_hits "$backend" measure
    fi
}

# ==================== Case 2 结束 ====================

# ==================== Case 3 开始 ====================
# 单卡，有效内存 100 GiB，填充期有内存淘汰。两端各用 16 个存储 worker，重启后测量本地 SSD 全命中。
run_case_3() {
    local -a CASE_ROWS=(
        # ID  LM_GiB  YR上限  YR预留  LM盘worker  YRworker  TP  请求数  输入   输出  并发  seed  GPU  LM盘  YR盘
         '3   100     112     12      16          16        1   64      16384  100   3     42    [0]  [0]   [1]'
    )
    local CHUNK_SIZE=256
    local CASE_ID DRAM_GIB YR_MAX_GIB YR_RESERVE_GIB LM_WORKERS YR_WORKERS
    local TP REQUESTS INPUT_TOKENS OUTPUT_TOKENS CONCURRENCY SEED CASE_GPU_IDS LM_DISK_IDS YR_DISK_IDS

    load_replay_case "${CASE_ROWS[0]}"
    [[ $CASE_ID == "$1" ]] || die "Case $1 的参数表编号为 $CASE_ID"
    run_backends case_3_steps
}

# 在当前后端执行 Case 3。校验和预览共用同一份配置。
case_3_steps() {
    local backend=$1 mode=$2
    local fill_profile=evalscope_1
    local measure_profile=evalscope_1

    select_case_backend "$backend"
    if [[ -n ${MEASURE_SOURCE:-} ]]; then
        load_measure_source "$backend"
    fi
    case $mode in
        validate) return 0 ;;
        preview)  preview_ssd_replay "$backend" "$fill_profile" "$measure_profile"; return ;;
        run)      ;;
        *)        die "未知执行模式：$mode" ;;
    esac

    local log_file offset KV_BYTES_PER_TOKEN replay_bytes
    prepare_case_backend "$backend"
    mkdir -p -- "$BACKEND_DIR/measure"

    if [[ -z ${MEASURE_SOURCE:-} ]]; then
        mkdir -p -- "$BACKEND_DIR/fill"
        # fill（填充轮）：从空缓存开始，验收模式下等写盘完成再停服务。
        begin_step 启动填充实例; start_services "$backend" fill
        if (( verify )); then
            begin_step 计算填充轮KV大小; KV_BYTES_PER_TOKEN=$(kv_bytes_per_token fill)
        fi
        begin_step 填充; run_evalscope fill "$fill_profile"
        if (( verify )); then
            begin_step 核对填充轮请求; check_replay_requests fill
            begin_step 等待持久化; wait_for_persistence "$backend"
        fi
        begin_step 停止填充实例; stop_services
    fi

    # measure（测量轮）：复用填充轮的 SSD 缓存目录，重放同一批请求。验收模式下核对本地盘命中。
    begin_step 启动测量实例; start_services "$backend" measure
    if (( verify )); then
        begin_step 核对正式轮KV大小; replay_bytes=$(kv_bytes_per_token measure "${SOURCE_KV_DTYPE:-}")
        if [[ -n ${MEASURE_SOURCE:-} ]]; then KV_BYTES_PER_TOKEN=$SOURCE_KV_BYTES; fi
        [[ $replay_bytes == "$KV_BYTES_PER_TOKEN" ]] || die "两轮的 KV 字节数不同：$KV_BYTES_PER_TOKEN → $replay_bytes"
        log_file="$BACKEND_DIR/logs/measure.vllm.log"
        offset=$(stat -c %s -- "$log_file") || offset=
        begin_step 采集测量前指标; snapshot_metrics measure before
    fi
    begin_step 正式测量; run_evalscope measure "$measure_profile"
    if (( verify )); then
        begin_step 采集测量后指标; snapshot_metrics measure after
        begin_step 截取测量轮日志
        # 缺少测量时段日志时留空，由需要日志的检查记录未验证。
        if [[ -z $offset ]] || ! tail -c "+$((offset + 1))" -- "$log_file" > "$BACKEND_DIR/measure/backend.log"; then
            : > "$BACKEND_DIR/measure/backend.log"
        fi
    fi
    begin_step 汇总正式轮性能; summarize_performance measure
    begin_step 停止测量实例; stop_services
    if (( verify )); then
        begin_step 核对重放请求; check_replay_requests measure fill
        begin_step 检查本地盘全命中; check_local_disk_hits "$backend" measure
    fi
}

# ==================== Case 3 结束 ====================

# ==================== Case 4 开始 ====================
# 本地 SSD 全命中：填充缓存，保盘重启，重放同一批请求。
run_case_4() {
    local -a CASE_ROWS=(
        # ID  LM_GiB  YR上限  YR预留  LM盘worker  YRworker  TP  请求数  输入   输出  并发  seed  GPU  LM盘  YR盘
         '4   220     232     12      16          16        1   64      16384  100   3     42    [0]    [0]   [1]'
    )
    local CHUNK_SIZE=256
    local CASE_ID DRAM_GIB YR_MAX_GIB YR_RESERVE_GIB LM_WORKERS YR_WORKERS
    local TP REQUESTS INPUT_TOKENS OUTPUT_TOKENS CONCURRENCY SEED CASE_GPU_IDS LM_DISK_IDS YR_DISK_IDS

    load_replay_case "${CASE_ROWS[0]}"
    [[ $CASE_ID == "$1" ]] || die "Case $1 的参数表编号为 $CASE_ID"
    run_backends case_4_steps
}

# 在当前后端执行 Case 4。校验和预览共用同一份配置。
case_4_steps() {
    local backend=$1 mode=$2
    local fill_profile=evalscope_1
    local measure_profile=evalscope_1

    select_case_backend "$backend"
    if [[ -n ${MEASURE_SOURCE:-} ]]; then
        load_measure_source "$backend"
    fi
    case $mode in
        validate) return 0 ;;
        preview)  preview_ssd_replay "$backend" "$fill_profile" "$measure_profile"; return ;;
        run)      ;;
        *)        die "未知执行模式：$mode" ;;
    esac

    local log_file offset KV_BYTES_PER_TOKEN replay_bytes
    prepare_case_backend "$backend"
    mkdir -p -- "$BACKEND_DIR/measure"

    if [[ -z ${MEASURE_SOURCE:-} ]]; then
        mkdir -p -- "$BACKEND_DIR/fill"
        # fill（填充轮）：从空缓存开始，验收模式下等写盘完成再停服务。
        begin_step 启动填充实例; start_services "$backend" fill
        if (( verify )); then
            begin_step 计算填充轮KV大小; KV_BYTES_PER_TOKEN=$(kv_bytes_per_token fill)
            begin_step 记录填充前指标; snapshot_metrics fill before
            snapshot_yr_eviction "$backend" before
        fi
        begin_step 填充; run_evalscope fill "$fill_profile"
        if (( verify )); then
            begin_step 核对填充轮请求; check_replay_requests fill
            begin_step 等待持久化; wait_for_persistence "$backend"
            begin_step 核对填充期内存淘汰; check_fill_eviction "$backend"
        fi
        begin_step 停止填充实例; stop_services
    fi

    # measure（测量轮）：复用填充轮的 SSD 缓存目录，重放同一批请求。验收模式下核对本地盘命中。
    begin_step 启动测量实例; start_services "$backend" measure
    if (( verify )); then
        begin_step 核对正式轮KV大小; replay_bytes=$(kv_bytes_per_token measure "${SOURCE_KV_DTYPE:-}")
        if [[ -n ${MEASURE_SOURCE:-} ]]; then KV_BYTES_PER_TOKEN=$SOURCE_KV_BYTES; fi
        [[ $replay_bytes == "$KV_BYTES_PER_TOKEN" ]] || die "两轮的 KV 字节数不同：$KV_BYTES_PER_TOKEN → $replay_bytes"
        log_file="$BACKEND_DIR/logs/measure.vllm.log"
        offset=$(stat -c %s -- "$log_file") || offset=
        begin_step 采集测量前指标; snapshot_metrics measure before
    fi
    begin_step 正式测量; run_evalscope measure "$measure_profile"
    if (( verify )); then
        begin_step 采集测量后指标; snapshot_metrics measure after
        begin_step 截取测量轮日志
        # 缺少测量时段日志时留空，由需要日志的检查记录未验证。
        if [[ -z $offset ]] || ! tail -c "+$((offset + 1))" -- "$log_file" > "$BACKEND_DIR/measure/backend.log"; then
            : > "$BACKEND_DIR/measure/backend.log"
        fi
    fi
    begin_step 汇总正式轮性能; summarize_performance measure
    begin_step 停止测量实例; stop_services
    if (( verify )); then
        begin_step 核对重放请求; check_replay_requests measure fill
        begin_step 检查本地盘全命中; check_local_disk_hits "$backend" measure
    fi
}

# ==================== Case 4 结束 ====================

# ==================== Case 5 开始 ====================
# 启用本地盘，同一实例重放全部命中 DRAM。
run_case_5() {
    local TRACK_SSD_READS=1
    local -a CASE_ROWS=(
        # ID  LM_GiB  YR上限  YR预留  LM盘worker  YRworker  TP  请求数  输入   输出  并发  seed  GPU  LM盘  YR盘
         '5   220     232     12      16          16        1   64      16384  100   3     42    [0]  [0]   [1]'
    )
    local CHUNK_SIZE=256
    local CASE_ID DRAM_GIB YR_MAX_GIB YR_RESERVE_GIB LM_WORKERS YR_WORKERS
    local TP REQUESTS INPUT_TOKENS OUTPUT_TOKENS CONCURRENCY SEED CASE_GPU_IDS LM_DISK_IDS YR_DISK_IDS

    load_replay_case "${CASE_ROWS[0]}"
    [[ $CASE_ID == "$1" ]] || die "Case $1 的参数表编号为 $CASE_ID"
    run_backends case_5_steps
}

# 填充、重放共用同一实例，分别收集业务报告和命中层证据。
case_5_steps() {
    local backend=$1 mode=$2
    local fill_profile=evalscope_1
    local measure_profile=evalscope_1

    select_case_backend "$backend"
    case $mode in
        validate) return 0 ;;
        preview)
            preview_dram_replay "$backend" "$fill_profile" "$measure_profile"
            return ;;
        run) ;;
        *) die "未知执行模式：$mode" ;;
    esac

    local KV_BYTES_PER_TOKEN log_file offset
    begin_step 准备后端; prepare_case_backend "$backend"
    mkdir -p "$BACKEND_DIR"/{fill,measure}

    # fill（填充轮）：使用空缓存，验收模式下等待本批输入 KV 写入。
    begin_step 启动填充实例; start_services "$backend" fill
    if (( verify )); then
        begin_step 计算填充轮KV大小; KV_BYTES_PER_TOKEN=$(kv_bytes_per_token fill)
    fi
    begin_step 填充; run_evalscope fill "$fill_profile"
    if (( verify )); then
        begin_step 核对填充轮请求; check_replay_requests fill
        begin_step 等待缓存写入; wait_for_dram_fill "$backend"
    fi
    wait_between_phases fill measure

    # measure（测量轮）：在同一服务上重放原请求。验收模式下检查输入 KV 来源。
    if (( verify )); then
        begin_step 采集测量前指标; snapshot_metrics measure before
        log_file="$BACKEND_DIR/logs/fill.vllm.log"
        offset=$(stat -c %s -- "$log_file") || offset=
    fi
    begin_step 正式测量; run_evalscope measure "$measure_profile"
    if (( verify )); then
        begin_step 采集测量后指标; snapshot_metrics measure after
        begin_step 截取测量日志
        if [[ -z $offset ]] || ! tail -c "+$((offset + 1))" -- "$log_file" > "$BACKEND_DIR/measure/backend.log"; then
            : > "$BACKEND_DIR/measure/backend.log"
        fi
    fi
    begin_step 汇总正式轮性能; summarize_performance measure
    begin_step 停止测量实例; stop_services
    if (( verify )); then
        begin_step 核对重放请求; check_replay_requests measure fill
        begin_step 检查内存全命中; check_dram_hits "$backend" measure
    fi
}

# ==================== Case 5 结束 ====================

# ==================== Case 6 开始 ====================
# 关闭本地盘，同一实例重放全部命中 DRAM。
run_case_6() {
    local -a CASE_ROWS=(
        # ID  LM_GiB  YR上限  YR预留  LM盘worker  YRworker  TP  请求数  输入   输出  并发  seed  GPU  LM盘  YR盘
         '6   220     232     12      -           16        1   64      16384  100   3     42    [0]  []    []'
    )
    local CHUNK_SIZE=256
    local CASE_ID DRAM_GIB YR_MAX_GIB YR_RESERVE_GIB LM_WORKERS YR_WORKERS
    local TP REQUESTS INPUT_TOKENS OUTPUT_TOKENS CONCURRENCY SEED CASE_GPU_IDS LM_DISK_IDS YR_DISK_IDS

    load_replay_case "${CASE_ROWS[0]}"
    [[ $CASE_ID == "$1" ]] || die "Case $1 的参数表编号为 $CASE_ID"
    run_backends case_6_steps
}

# 填充、重放共用同一实例，分别收集业务报告和命中层证据。
case_6_steps() {
    local backend=$1 mode=$2
    local fill_profile=evalscope_1
    local measure_profile=evalscope_1

    select_case_backend "$backend"
    case $mode in
        validate) return 0 ;;
        preview)
            preview_dram_replay "$backend" "$fill_profile" "$measure_profile"
            return ;;
        run) ;;
        *) die "未知执行模式：$mode" ;;
    esac

    local KV_BYTES_PER_TOKEN log_file offset
    begin_step 准备后端; prepare_case_backend "$backend"
    mkdir -p "$BACKEND_DIR"/{fill,measure}

    # fill（填充轮）：使用空缓存，验收模式下等待本批输入 KV 写入。
    begin_step 启动填充实例; start_services "$backend" fill
    if (( verify )); then
        begin_step 计算填充轮KV大小; KV_BYTES_PER_TOKEN=$(kv_bytes_per_token fill)
    fi
    begin_step 填充; run_evalscope fill "$fill_profile"
    if (( verify )); then
        begin_step 核对填充轮请求; check_replay_requests fill
        begin_step 等待缓存写入; wait_for_dram_fill "$backend"
    fi
    wait_between_phases fill measure

    # measure（测量轮）：在同一服务上重放原请求。验收模式下检查输入 KV 来源。
    if (( verify )); then
        begin_step 采集测量前指标; snapshot_metrics measure before
        log_file="$BACKEND_DIR/logs/fill.vllm.log"
        offset=$(stat -c %s -- "$log_file") || offset=
    fi
    begin_step 正式测量; run_evalscope measure "$measure_profile"
    if (( verify )); then
        begin_step 采集测量后指标; snapshot_metrics measure after
        begin_step 截取测量日志
        if [[ -z $offset ]] || ! tail -c "+$((offset + 1))" -- "$log_file" > "$BACKEND_DIR/measure/backend.log"; then
            : > "$BACKEND_DIR/measure/backend.log"
        fi
    fi
    begin_step 汇总正式轮性能; summarize_performance measure
    begin_step 停止测量实例; stop_services
    if (( verify )); then
        begin_step 核对重放请求; check_replay_requests measure fill
        begin_step 检查内存全命中; check_dram_hits "$backend" measure
    fi
}

# ==================== Case 6 结束 ====================

# ==================== Case 7 开始 ====================
# 本地 SSD 全命中：填充缓存，保盘重启，重放同一批请求。
run_case_7() {
    local -a CASE_ROWS=(
        # ID  LM_GiB  YR上限  YR预留  LM盘worker  YRworker  TP  请求数  输入   输出  并发  seed  GPU  LM盘  YR盘
         '7   220     125     15      16          16        2   64      16384  100   3     42    [0,1]  [0]   [1]'
    )
    local CHUNK_SIZE=256
    local CASE_ID DRAM_GIB YR_MAX_GIB YR_RESERVE_GIB LM_WORKERS YR_WORKERS
    local TP REQUESTS INPUT_TOKENS OUTPUT_TOKENS CONCURRENCY SEED CASE_GPU_IDS LM_DISK_IDS YR_DISK_IDS

    load_replay_case "${CASE_ROWS[0]}"
    [[ $CASE_ID == "$1" ]] || die "Case $1 的参数表编号为 $CASE_ID"
    run_backends case_7_steps
}

# 在当前后端执行 Case 7。校验和预览共用同一份配置。
case_7_steps() {
    local backend=$1 mode=$2
    local fill_profile=evalscope_1
    local measure_profile=evalscope_1

    select_case_backend "$backend"
    if [[ -n ${MEASURE_SOURCE:-} ]]; then
        load_measure_source "$backend"
    fi
    case $mode in
        validate) return 0 ;;
        preview)  preview_ssd_replay "$backend" "$fill_profile" "$measure_profile"; return ;;
        run)      ;;
        *)        die "未知执行模式：$mode" ;;
    esac

    local log_file offset KV_BYTES_PER_TOKEN replay_bytes
    prepare_case_backend "$backend"
    mkdir -p -- "$BACKEND_DIR/measure"

    if [[ -z ${MEASURE_SOURCE:-} ]]; then
        mkdir -p -- "$BACKEND_DIR/fill"
        # fill（填充轮）：从空缓存开始，验收模式下等写盘完成再停服务。
        begin_step 启动填充实例; start_services "$backend" fill
        if (( verify )); then
            begin_step 计算填充轮KV大小; KV_BYTES_PER_TOKEN=$(kv_bytes_per_token fill)
        fi
        begin_step 填充; run_evalscope fill "$fill_profile"
        if (( verify )); then
            begin_step 核对填充轮请求; check_replay_requests fill
            begin_step 等待持久化; wait_for_persistence "$backend"
        fi
        begin_step 停止填充实例; stop_services
    fi

    # measure（测量轮）：复用填充轮的 SSD 缓存目录，重放同一批请求。验收模式下核对本地盘命中。
    begin_step 启动测量实例; start_services "$backend" measure
    if (( verify )); then
        begin_step 核对正式轮KV大小; replay_bytes=$(kv_bytes_per_token measure "${SOURCE_KV_DTYPE:-}")
        if [[ -n ${MEASURE_SOURCE:-} ]]; then KV_BYTES_PER_TOKEN=$SOURCE_KV_BYTES; fi
        [[ $replay_bytes == "$KV_BYTES_PER_TOKEN" ]] || die "两轮的 KV 字节数不同：$KV_BYTES_PER_TOKEN → $replay_bytes"
        log_file="$BACKEND_DIR/logs/measure.vllm.log"
        offset=$(stat -c %s -- "$log_file") || offset=
        begin_step 采集测量前指标; snapshot_metrics measure before
    fi
    begin_step 正式测量; run_evalscope measure "$measure_profile"
    if (( verify )); then
        begin_step 采集测量后指标; snapshot_metrics measure after
        begin_step 截取测量轮日志
        # 缺少测量时段日志时留空，由需要日志的检查记录未验证。
        if [[ -z $offset ]] || ! tail -c "+$((offset + 1))" -- "$log_file" > "$BACKEND_DIR/measure/backend.log"; then
            : > "$BACKEND_DIR/measure/backend.log"
        fi
    fi
    begin_step 汇总正式轮性能; summarize_performance measure
    begin_step 停止测量实例; stop_services
    if (( verify )); then
        begin_step 核对重放请求; check_replay_requests measure fill
        begin_step 检查本地盘全命中; check_local_disk_hits "$backend" measure
    fi
}

# ==================== Case 7 结束 ====================

# ==================== Case 8 开始 ====================
# 单卡：灌入独立前缀，冲刷 GPU 缓存，再换尾段验证 DRAM 部分命中。
run_case_8() {
    local -a CASE_ROWS=(
        # ID  LM_GiB  YR上限  YR预留  LM盘worker  YRworker  TP  请求数  输入   最大输出  最小输出  并发  seed  GPU  LM盘  YR盘
         '8   220     232     12      -           16        1   32      16000  200       160       3     5700  [0]  []    []'
    )
    local CASE_ID DRAM_GIB YR_MAX_GIB YR_RESERVE_GIB LM_WORKERS YR_WORKERS TP REQUESTS
    local INPUT_TOKENS OUTPUT_TOKENS MIN_OUTPUT_TOKENS CONCURRENCY SEED CASE_GPU_IDS LM_DISK_IDS YR_DISK_IDS
    local PROMPT_TOKEN_DETAILS=1 LM_RETRIEVAL_LOG=DEBUG
    local CHUNK_SIZE=256 TARGET_PERCENT=60 TAIL_EXTRA=20 REPLAY_OFFSET=4321
    load_replay_case "${CASE_ROWS[0]}" output_range
    [[ $CASE_ID == "$1" ]] || die "Case $1 的参数表编号为 $CASE_ID"
    run_backends case_8_steps
}

case_8_steps() {
    local backend=$1 mode=$2
    local fill_profile=evalscope_2
    local flush_profile=evalscope_3
    local measure_profile=evalscope_2

    select_case_backend "$backend"
    case $mode in
        validate) return 0 ;;
        preview)  preview_partial_dram "$backend" "$fill_profile" "$flush_profile" "$measure_profile"; return ;;
        run)      ;;
        *)        die "未知执行模式：$mode" ;;
    esac
    begin_step 准备后端; prepare_case_backend "$backend"
    mkdir -p "$BACKEND_DIR"/{fill,flush,measure}
    begin_step 启动实例; start_services "$backend" measure
    begin_step 填充前缀; run_evalscope fill "$fill_profile"
    if (( verify )); then
        begin_step 核对填充请求; check_partial_workload fill
    fi
    wait_between_phases fill flush
    begin_step 冲刷GPU缓存; run_evalscope flush "$flush_profile"
    if (( verify )); then
        begin_step 核对冲刷请求; check_partial_workload flush "$flush_profile"
    fi
    wait_between_phases flush measure

    # measure：重放已填充的前缀。验收模式下逐请求核对 DRAM 命中。
    if (( verify )); then
        local log_file="$BACKEND_DIR/logs/measure.vllm.log" offset
        begin_step 采集测量前指标; snapshot_metrics measure before
        offset=$(stat -c %s -- "$log_file") || offset=
    fi
    begin_step 正式测量; run_evalscope measure "$measure_profile"
    if (( verify )); then
        begin_step 采集测量后指标; snapshot_metrics measure after
        begin_step 截取本轮日志
        if [[ -z $offset ]] || ! tail -c "+$((offset + 1))" -- "$log_file" > "$BACKEND_DIR/measure/backend.log"; then
            : > "$BACKEND_DIR/measure/backend.log"
        fi
    fi
    begin_step 汇总正式轮性能; summarize_performance measure
    begin_step 停止测量实例; stop_services
    if (( verify )); then
        begin_step 核对测量请求; check_partial_workload measure
        begin_step 核对DRAM部分命中; check_partial_dram_hits "$backend"
    fi
}
# ==================== Case 8 结束 ====================


# ==================== Case 9 开始 ====================
# 双卡 TP=2：两张卡处理同一业务请求，验收时按请求统计一次。
run_case_9() {
    local -a CASE_ROWS=(
        # ID  LM_GiB  YR上限  YR预留  LM盘worker  YRworker  TP  请求数  输入   最大输出  最小输出  并发  seed  GPU    LM盘  YR盘
         '9   220     125     15      -           16        2   32      16000  200       160       16    5700  [0,1]  []    []'
    )
    local CASE_ID DRAM_GIB YR_MAX_GIB YR_RESERVE_GIB LM_WORKERS YR_WORKERS TP REQUESTS
    local INPUT_TOKENS OUTPUT_TOKENS MIN_OUTPUT_TOKENS CONCURRENCY SEED CASE_GPU_IDS LM_DISK_IDS YR_DISK_IDS
    local PROMPT_TOKEN_DETAILS=1 LM_RETRIEVAL_LOG=DEBUG
    local CHUNK_SIZE=256 TARGET_PERCENT=60 TAIL_EXTRA=20 REPLAY_OFFSET=4321
    load_replay_case "${CASE_ROWS[0]}" output_range
    [[ $CASE_ID == "$1" ]] || die "Case $1 的参数表编号为 $CASE_ID"
    run_backends case_9_steps
}

case_9_steps() {
    local backend=$1 mode=$2
    local fill_profile=evalscope_2
    local flush_profile=evalscope_4
    local measure_profile=evalscope_2

    select_case_backend "$backend"
    case $mode in
        validate) return 0 ;;
        preview)  preview_partial_dram "$backend" "$fill_profile" "$flush_profile" "$measure_profile"; return ;;
        run)      ;;
        *)        die "未知执行模式：$mode" ;;
    esac
    begin_step 准备后端; prepare_case_backend "$backend"
    mkdir -p "$BACKEND_DIR"/{fill,flush,measure}
    begin_step 启动实例; start_services "$backend" measure
    begin_step 填充前缀; run_evalscope fill "$fill_profile"
    if (( verify )); then
        begin_step 核对填充请求; check_partial_workload fill
    fi
    wait_between_phases fill flush
    begin_step 冲刷GPU缓存; run_evalscope flush "$flush_profile"
    if (( verify )); then
        begin_step 核对冲刷请求; check_partial_workload flush "$flush_profile"
    fi
    wait_between_phases flush measure

    # measure：重放已填充的前缀。验收模式下逐请求核对 DRAM 命中。
    if (( verify )); then
        local log_file="$BACKEND_DIR/logs/measure.vllm.log" offset
        begin_step 采集测量前指标; snapshot_metrics measure before
        offset=$(stat -c %s -- "$log_file") || offset=
    fi
    begin_step 正式测量; run_evalscope measure "$measure_profile"
    if (( verify )); then
        begin_step 采集测量后指标; snapshot_metrics measure after
        begin_step 截取本轮日志
        if [[ -z $offset ]] || ! tail -c "+$((offset + 1))" -- "$log_file" > "$BACKEND_DIR/measure/backend.log"; then
            : > "$BACKEND_DIR/measure/backend.log"
        fi
    fi
    begin_step 汇总正式轮性能; summarize_performance measure
    begin_step 停止测量实例; stop_services
    if (( verify )); then
        begin_step 核对测量请求; check_partial_workload measure
        begin_step 核对DRAM部分命中; check_partial_dram_hits "$backend"
    fi
}
# ==================== Case 9 结束 ====================

# ==================== Case 10 开始 ====================
run_case_10() {
    local -a CASE_ROWS=(
        # ID  LM_GiB  YR上限  YR预留  LM盘worker  YRworker  TP  请求数  输入   输出  并发  seed  GPU  LM盘  YR盘
         '10  120     120     10      8           16        1   192     16384  1     3     42    [0]  [0]   [1]'
    )
    local CHUNK_SIZE=256
    local CASE_ID DRAM_GIB YR_MAX_GIB YR_RESERVE_GIB LM_WORKERS YR_WORKERS
    local TP REQUESTS INPUT_TOKENS OUTPUT_TOKENS CONCURRENCY SEED CASE_GPU_IDS LM_DISK_IDS YR_DISK_IDS

    load_replay_case "${CASE_ROWS[0]}"
    [[ $CASE_ID == "$1" ]] || die "Case $1 的参数表编号为 $CASE_ID"
    run_backends case_10_steps
}

# 在当前后端执行 Case 10。校验和预览共用同一份配置。
case_10_steps() {
    local backend=$1 mode=$2
    local fill_profile=evalscope_1
    local measure_profile=evalscope_1

    select_case_backend "$backend"
    if [[ -n ${MEASURE_SOURCE:-} ]]; then
        load_measure_source "$backend"
    fi
    case $mode in
        validate) return 0 ;;
        preview)  preview_ssd_replay "$backend" "$fill_profile" "$measure_profile"; return ;;
        run)      ;;
        *)        die "未知执行模式：$mode" ;;
    esac

    local log_file offset KV_BYTES_PER_TOKEN replay_bytes
    prepare_case_backend "$backend"
    mkdir -p -- "$BACKEND_DIR/measure"

    if [[ -z ${MEASURE_SOURCE:-} ]]; then
        mkdir -p -- "$BACKEND_DIR/fill"
        # fill（填充轮）：从空缓存开始，验收模式下等写盘完成再停服务。
        begin_step 启动填充实例; start_services "$backend" fill
        if (( verify )); then
            begin_step 计算填充轮KV大小; KV_BYTES_PER_TOKEN=$(kv_bytes_per_token fill)
        fi
        begin_step 填充; run_evalscope fill "$fill_profile"
        if (( verify )); then
            begin_step 核对填充轮请求; check_replay_requests fill
            begin_step 等待持久化; wait_for_persistence "$backend"
        fi
        begin_step 停止填充实例; stop_services
    fi

    # measure（测量轮）：复用填充轮的 SSD 缓存目录，重放同一批请求。验收模式下核对本地盘命中。
    begin_step 启动测量实例; start_services "$backend" measure
    if (( verify )); then
        begin_step 核对正式轮KV大小; replay_bytes=$(kv_bytes_per_token measure "${SOURCE_KV_DTYPE:-}")
        if [[ -n ${MEASURE_SOURCE:-} ]]; then KV_BYTES_PER_TOKEN=$SOURCE_KV_BYTES; fi
        [[ $replay_bytes == "$KV_BYTES_PER_TOKEN" ]] || die "两轮的 KV 字节数不同：$KV_BYTES_PER_TOKEN → $replay_bytes"
        log_file="$BACKEND_DIR/logs/measure.vllm.log"
        offset=$(stat -c %s -- "$log_file") || offset=
        begin_step 采集测量前指标; snapshot_metrics measure before
    fi
    begin_step 正式测量; run_evalscope measure "$measure_profile"
    if (( verify )); then
        begin_step 采集测量后指标; snapshot_metrics measure after
        begin_step 截取测量轮日志
        # 缺少测量时段日志时留空，由需要日志的检查记录未验证。
        if [[ -z $offset ]] || ! tail -c "+$((offset + 1))" -- "$log_file" > "$BACKEND_DIR/measure/backend.log"; then
            : > "$BACKEND_DIR/measure/backend.log"
        fi
    fi
    begin_step 汇总正式轮性能; summarize_performance measure
    begin_step 停止测量实例; stop_services
    if (( verify )); then
        begin_step 核对重放请求; check_replay_requests measure fill
        begin_step 检查本地盘全命中; check_local_disk_hits "$backend" measure
    fi
}

# ==================== Case 10 结束 ====================


# 输出干跑配置和三轮实际命令。
preview_partial_dram() {
    local backend=$1 fill_profile=$2 flush_profile=$3 measure_profile=$4
    render_config "$backend" >/dev/null
    printf '\nCase %s / %s（GPU=[%s]，TP=%s）\n' "$CASE_ID" "$backend" "$CASE_GPU_IDS" "$TP"
    if (( verify )); then
        printf '同一实例：填充 → 核对填充请求 → 等待 %s 秒 → 冲刷 GPU → 核对冲刷请求 → 等待 %s 秒 → 采集指标并换尾段重放 → 汇总 → 停服务 → 核对请求和 DRAM 命中。\n' "$PHASE_GAP_SECONDS" "$PHASE_GAP_SECONDS"
    else
        printf '同一实例：填充 → 等待 %s 秒 → 冲刷 GPU → 等待 %s 秒 → 换尾段重放 → 汇总 → 停服务。\n' "$PHASE_GAP_SECONDS" "$PHASE_GAP_SECONDS"
    fi
    preview_evalscope "$backend" fill "$fill_profile"
    preview_evalscope "$backend" flush "$flush_profile"
    preview_evalscope "$backend" measure "$measure_profile"
}

# 核对每轮报告及逐请求记录，保存用于匹配服务端日志的请求编号。
check_partial_workload() {
    local stage=$1 stage_dir="$BACKEND_DIR/$1"
    if [[ $stage == flush ]]; then
        local profile=$2
        "$profile" "$stage" "$stage_dir" check_workload_records
    else
        check_workload_records "$stage_dir" "$REQUESTS" "$CONCURRENCY" \
            "$INPUT_TOKENS" "$((INPUT_TOKENS + TAIL_EXTRA))" "$MIN_OUTPUT_TOKENS" "$OUTPUT_TOKENS"
    fi
}

# 按预期请求数、并发和长度范围检查 EvalScope 报告与逐请求记录。
check_workload_records() {
    local stage_dir=$1 count=$2 parallel=$3 min_input=$4 max_input=$5 min_output=$6 max_output=$7
    record_step_result "$stage_dir" "$count" "$parallel" "$min_input" "$max_input" "$min_output" "$max_output" <<'PY'
import base64
import hashlib
import io
import json
import pickle
import sqlite3
import sys
from pathlib import Path

stage = Path(sys.argv[1])
n, concurrency, low, high, min_output, max_output = map(int, sys.argv[2:])
row = {}

class Failed(Exception):
    pass

class PlainData(pickle.Unpickler):
    def find_class(self, module, name):
        raise ValueError("unsupported object in EvalScope response")

try:
    reports = list(stage.rglob("benchmark_summary.json"))
    if len(reports) != 1:
        raise ValueError(f"{stage.name}: expected one summary, found {len(reports)}")
    report = json.loads(reports[0].read_text())
    good, bad = report["Success Requests"], report["Failed Requests"]
    row.update({stage.name + "_success": good, stage.name + "_failed": bad})
    if (good, bad, report["Total Requests"], report["Concurrency"]) != (n, 0, n, concurrency):
        raise Failed(f"{stage.name}: {good} successes, {bad} failures, expected {n} at concurrency {concurrency}")
    manifest = []
    ids = set()
    hashes = set()
    db = reports[0].with_name("benchmark_data.db").resolve()
    with sqlite3.connect(db.as_uri() + "?mode=ro", uri=True) as conn:
        records = conn.execute("SELECT rowid, request, response_messages, success, is_stream, prompt_tokens, completion_tokens FROM result")
        for row_id, req, resp, ok, stream, inputs, outputs in records:
            if (ok, stream) != (1, 1) or not low <= inputs <= high or not min_output <= outputs <= max_output:
                raise Failed(f"{stage.name}: invalid per-request status, stream, input or output length ({ok}, {stream}, {inputs}, {outputs})")
            messages = json.loads(req)["messages"]
            chunks = PlainData(io.BytesIO(base64.b64decode(resp))).load()
            request_ids = {chunk["id"] for chunk in chunks if chunk.get("id")}
            if len(request_ids) != 1:
                raise ValueError(f"{stage.name}: missing or inconsistent server request ID")
            request_id, = request_ids
            digest = hashlib.sha256(json.dumps(messages, sort_keys=True).encode()).hexdigest()
            if digest in hashes or request_id in ids:
                raise Failed(f"{stage.name}: duplicate prompt or server request ID")
            hashes.add(digest)
            ids.add(request_id)
            manifest.append(dict(rowid=row_id, request_id=request_id, prompt_tokens=inputs, prompt_sha256=digest))
    if len(ids) != n:
        raise Failed(f"{stage.name}: expected {n} distinct requests, found {len(ids)}")
    (stage / "requests.json").write_text(json.dumps(manifest, indent=2) + "\n")
except Failed as exc:
    row.update(status="FAIL", reason=str(exc))
except (OSError, KeyError, TypeError, ValueError, EOFError, pickle.UnpicklingError, sqlite3.Error) as exc:
    row.update(status="UNVERIFIED", reason=str(exc))
print(json.dumps(row))
sys.exit(int("status" in row))
PY
}

# 按实际分词计算每条请求可复用的整块，再用取回记录和 vLLM 指标核对来源。
check_partial_dram_hits() {
    record_step_result "$1" "$BACKEND_DIR" "$MODEL_DIR" "$REQUESTS" "$CHUNK_SIZE" "$TP" "$TARGET_PERCENT" "$INPUT_TOKENS" <<'PY'
import json
import math
import re
import sqlite3
import sys
from collections import defaultdict
from pathlib import Path

from transformers import AutoTokenizer

backend, root, model_dir = sys.argv[1:4]
root = Path(root)
n, chunk, tp, target, input_len = map(int, sys.argv[4:])
phase = root / "measure"
row = {"partial_dram_hit_status": "", "nominal_prefix_tokens": input_len * target // 100 // chunk * chunk}
row["nominal_hit_pct"] = 100 * row["nominal_prefix_tokens"] / input_len

class Failed(Exception):
    pass

def requests(stage, tokenizer):
    path = root / stage
    dbs = list(path.rglob("benchmark_data.db"))
    if len(dbs) != 1:
        raise ValueError(f"{stage}: expected one EvalScope database")
    recorded = {r["rowid"]: r for r in json.loads((path / "requests.json").read_text())}
    with sqlite3.connect(dbs[0].resolve().as_uri() + "?mode=ro", uri=True) as conn:
        for index, req in conn.execute("SELECT rowid, request FROM result"):
            record = recorded.pop(index)
            ids = tokenizer.apply_chat_template(json.loads(req)["messages"], tokenize=True,
                                                add_generation_prompt=True, return_dict=False)
            if len(ids) != record["prompt_tokens"]:
                raise ValueError(f"{stage}: local tokenization differs from vLLM for {record['request_id']}")
            yield record, ids
    if recorded:
        raise ValueError(f"{stage}: request records missing from SQLite")

def expected_prefixes():
    tokenizer = AutoTokenizer.from_pretrained(model_dir, local_files_only=True)
    populated = {tuple(ids[:chunk]): (rec, ids) for rec, ids in requests("fill", tokenizer)}
    if len(populated) != n:
        raise Failed("fill: each request needs a distinct prefix")
    for _, ids in requests("flush", tokenizer):
        if tuple(ids[:chunk]) in populated:
            raise Failed("flush: a flush request reused a business prefix")
    result = {}
    for rec, ids in requests("measure", tokenizer):
        matched = populated.pop(tuple(ids[:chunk]), None)
        if matched is None:
            raise Failed("measure: missing or reused populated prefix")
        fill, original = matched
        common = next((i for i, (x, y) in enumerate(zip(original, ids)) if x != y), min(len(original), len(ids)))
        if common >= min(len(original), len(ids)) or common < row["nominal_prefix_tokens"] - chunk:
            raise Failed(f"measure: prefix/tail differs from the intended workload for {rec['request_id']}")
        result[rec["request_id"]] = dict(prompt_tokens=len(ids), shared_prefix_tokens=common,
            expected_dram_tokens=common // chunk * chunk, populated_request_id=fill["request_id"])
    if populated or len(result) != n:
        raise Failed("measure: incomplete pairing with fill")
    return result

def read_counter(file, name, **labels):
    values = []
    for line in file.read_text().splitlines():
        match = re.fullmatch(r'([\w:]+)(?:\{(.*)\})?\s+(\S+)(?:\s+\d+)?', line)
        if match and match[1] == name:
            tags = dict(re.findall(r'(\w+)="([^"]*)"', match[2] or ""))
            if labels.items() <= tags.items():
                values.append(float(match[3]))
    if not values or any(not math.isfinite(v) for v in values):
        raise ValueError(f"{file.name}: missing or invalid {name} {labels}")
    return sum(values)

def delta(name, **labels):
    before, after = [read_counter(phase / (side + ".vllm.prom"), name, **labels) for side in ("before", "after")]
    if after < before:
        raise ValueError(f"{name}: counter reset")
    return after - before

def request_key(raw, expected):
    if raw in expected:
        return raw
    base, _, suffix = raw.rpartition("-")
    if base in expected and re.fullmatch(r"[0-9a-fA-F]+", suffix):
        return base
    return None

def record_hit(per_id, key, rank, tokens):
    if rank in per_id[key]:
        raise ValueError(f"duplicate retrieval for {key} on rank {rank}")
    per_id[key][rank] = tokens

def read_retrievals(expected):
    per_id = defaultdict(dict)
    if backend == "lmcache":
        # 只有 DRAM L1 的配置，才可将 MP_RETRIEVE_END 认作 DRAM 实际读取。
        config = (root / "config" / "lmcache.args").read_text()
        if any(arg.lstrip().startswith("--l2-adapter") for arg in config.splitlines()):
            raise ValueError("LMCache has an L2 adapter; a completed transfer alone cannot establish DRAM residency")
        # 本模型各层同构，每个 rank 的一个对象对应一个 KV 块。
        log = root / "logs" / "measure.lmcache.log"
        pat = re.compile(r"MP retrieve end: session=(\S+) device=cuda:(\d+) retrieved_count=(\d+)")
        with log.open(errors="replace") as src:
            for line in src:
                match = pat.search(line)
                if match:
                    key = request_key(match[1], expected)
                    if key:
                        record_hit(per_id, key, int(match[2]), int(match[3]) * chunk)
    else:
        log = (phase / "backend.log").read_text(errors="replace")
        pat = re.compile(r"finished retrieve, req_id ([^,]+), retrieved tokens number:\s*(\d+),[^\n]*?request_tokens:\s*(\d+)")
        for line in log.splitlines():
            match = pat.search(line)
            if not match:
                continue
            key = request_key(match[1], expected)
            if key is None:
                raise ValueError(f"unexpected request in measurement log: {match[1]}")
            rank = re.search(r"Worker_TP(\d+)", line)
            if tp > 1 and not rank:
                raise ValueError(f"missing TP rank for {key}")
            if int(match[3]) != expected[key]["prompt_tokens"]:
                raise Failed(f"YRCache and EvalScope prompt lengths differ for {key}")
            record_hit(per_id, key, int(rank[1]) if rank else 0, int(match[2]))
        get = (r"Metric of Get sequence batch[^\n]*?total input tokens (\d+),? hit on cpu memory tokens (\d+), "
               r"hit on local disk tokens (\d+), hit on shared storage tokens (\d+)")
        tiers = [tuple(map(int, vals)) for vals in re.findall(get, log)]
        if not tiers:
            raise ValueError("YRCache Get tier evidence missing")
        total, dram, disk, shared = map(sum, zip(*tiers))
        if disk or shared or total != dram:
            raise Failed("YRCache reports non-DRAM retrievals")
        if dram != sum(sum(ranks.values()) for ranks in per_id.values()):
            raise ValueError("YRCache tier totals do not match completed retrievals across ranks")
    return per_id

try:
    expected = expected_prefixes()
    total = sum(r["prompt_tokens"] for r in expected.values())
    expected_total = sum(r["expected_dram_tokens"] for r in expected.values())
    row.update(input_tokens_actual=total, expected_dram_tokens=expected_total,
               expected_dram_hit_pct=round(100 * expected_total / total, 4))
    if delta("vllm:request_success_total") != n:
        raise ValueError("vLLM measurement window includes missing or additional requests")
    for source, field in (("local_cache_hit", "gpu_hit_tokens"), ("external_kv_transfer", "external_tokens"),
                          ("local_compute", "local_compute_tokens")):
        row[field] = delta("vllm:prompt_tokens_by_source_total", source=source)
    if row["gpu_hit_tokens"] + row["external_tokens"] + row["local_compute_tokens"] != total:
        raise ValueError("vLLM source counts do not match EvalScope input tokens")
    per_id = read_retrievals(expected)
    row["unique_retrieval_requests"] = len(per_id)
    if len(per_id) != n:
        raise ValueError(f"{backend}: completed retrieval evidence for {len(per_id)}/{n} requests")
    logical = 0
    for key, entry in expected.items():
        ranks = per_id[key]
        if set(ranks) != set(range(tp)):
            raise ValueError(f"{backend}: incomplete rank evidence for {key}: {sorted(ranks)}")
        if len(set(ranks.values())) != 1:
            raise Failed(f"{backend}: TP ranks retrieved different lengths for {key}")
        entry["retrieved_tokens_by_rank"] = ranks
        logical += ranks[0]
    row.update(dram_tokens=logical, dram_hit_pct=round(100 * logical / total, 4))
    if any(record["retrieved_tokens_by_rank"][0] != record["expected_dram_tokens"] for record in expected.values()):
        raise Failed("retrieved DRAM tokens differ from the chunk-aligned real prefix in at least one request")
    if row["gpu_hit_tokens"] or row["external_tokens"] != logical:
        raise Failed("vLLM GPU/external token counts disagree with DRAM-only reuse")
    row["partial_dram_hit_status"] = "PASS"
except Failed as exc:
    row.update(status="FAIL", partial_dram_hit_status="FAIL", reason=str(exc))
except (OSError, KeyError, IndexError, TypeError, ValueError, sqlite3.Error) as exc:
    row.update(status="UNVERIFIED", partial_dram_hit_status="UNVERIFIED", reason=str(exc))
(phase / "dram_hits.json").write_text(json.dumps({"summary": row, "requests": locals().get("expected", {})}, indent=2) + "\n")
print(json.dumps(row))
sys.exit(int(row["partial_dram_hit_status"] != "PASS"))
PY
}


# ---------- 公共函数 ----------

# 读取重放测试横表，校验 GPU 列表和张量并行度（TP）是否匹配。
load_replay_case() {
    local gpus gpu seen=, id='(0|[1-9][0-9]*)'
    local -a devices output_fields=(OUTPUT_TOKENS)
    if [[ ${2:-} == output_range ]]; then output_fields+=(MIN_OUTPUT_TOKENS); fi
    read -r CASE_ID DRAM_GIB YR_MAX_GIB YR_RESERVE_GIB LM_WORKERS YR_WORKERS \
        TP REQUESTS INPUT_TOKENS "${output_fields[@]}" CONCURRENCY SEED gpus LM_DISK_IDS YR_DISK_IDS <<< "$1"
    if [[ ${2:-} == output_range ]]; then
        [[ $OUTPUT_TOKENS =~ ^[1-9][0-9]*$ && $MIN_OUTPUT_TOKENS =~ ^(0|[1-9][0-9]*)$ ]] &&
            (( MIN_OUTPUT_TOKENS <= OUTPUT_TOKENS )) ||
            die "Case $CASE_ID 的输出范围无效：最大 $OUTPUT_TOKENS，最小 $MIN_OUTPUT_TOKENS"
    fi
    [[ $gpus =~ ^\[($id(,$id)*)\]$ ]] || die "Case $CASE_ID 的 GPU 列表无效：$gpus"
    CASE_GPU_IDS=${BASH_REMATCH[1]}
    IFS=, read -r -a devices <<< "$CASE_GPU_IDS"
    [[ $TP == "${#devices[@]}" ]] || die "Case $CASE_ID 的 TP=$TP 与 GPU 列表 $gpus 的卡数不一致"
    for gpu in "${devices[@]}"; do
        [[ $seen != *",$gpu,"* ]] || die "Case $CASE_ID 的 GPU 列表有重复卡号：$gpus"
        seen+="$gpu,"
    done
}


# 打印当前 Case 的后端配置、测量步骤和 EvalScope 命令。
preview_dram_replay() {
    local backend=$1 fill_profile=$2 measure_profile=$3
    DISK_DIR=; if [[ -n $DISK_ROOT ]]; then DISK_DIR="$DISK_ROOT/<本次独立缓存目录>"; fi
    render_config "$backend" >/dev/null
    printf '\nCase %s / %s：TP=%s，SSD=%s，测试目标为正式轮全部命中 DRAM。\n' "$CASE_ID" "$backend" "$TP" "${DISK_DIR:-关闭}"
    if (( verify )); then
        printf '启动 → 填充 → 核对请求并等待缓存写入 → 等待 %s 秒 → 采集指标并同实例重放 → 汇总 → 停服务 → 核对请求和 DRAM 命中\n' "$PHASE_GAP_SECONDS"
    else
        printf '启动 → 填充 → 等待 %s 秒 → 同实例重放 → 汇总 → 停服务\n' "$PHASE_GAP_SECONDS"
    fi
    preview_evalscope "$backend" fill "$fill_profile"
    preview_evalscope "$backend" measure "$measure_profile"
}

# 等候写入本批输入 KV。启用 LMCache 本地盘时，同时等异步写盘完成。
wait_for_dram_fill() {
    setsid -- "$PYTHON" - "$1" "$TIER_URL" "$BACKEND_DIR/fill/dram_fill.prom" \
        "$REQUESTS" "$INPUT_TOKENS" "$CHUNK_SIZE" "$KV_BYTES_PER_TOKEN" "$DISK_DIR" "${DRAIN_TIMEOUT:-300}" <<'PY' &
import sys
import time
from pathlib import Path
from urllib.request import urlopen

backend, url, evidence = sys.argv[1:4]
n, length, chunk, token_bytes = map(int, sys.argv[4:8])
ssd, timeout = sys.argv[8:]
expected_bytes = n * length * token_bytes
chunks = n * ((length + chunk - 1) // chunk)
deadline = time.monotonic() + int(timeout)

def metric(text, name, label=""):
    rows = [float(line.rsplit(None, 1)[1]) for line in text.splitlines()
            if line.startswith((name + " ", name + "{")) and label in line]
    if not rows:
        raise ValueError("missing metric " + name)
    return sum(rows)

reason = "cache writes pending"
while time.monotonic() < deadline:
    try:
        with urlopen(url, timeout=5) as r:
            data = r.read().decode()
        Path(evidence).write_text(data)
        if backend == "lmcache":
            ready = (metric(data, "lmcache_mp_l1_memory_usage_bytes") >= expected_bytes
                     and metric(data, "lmcache_mp_l0_l1_store_bytes_total") >= expected_bytes)
            if ready and ssd:
                submitted = metric(data, "lmcache_mp_l2_store_submitted_objects_chunks_total")
                ready = submitted >= chunks and submitted == metric(data, "lmcache_mp_l2_store_completed_objects_chunks_total")
        else:
            ready = (metric(data, "yrcache_client_store_tokens_total") >= n * length
                     and metric(data, "yrcache_engine_worker_queue_pending") == 0)
            if ready and ssd:
                ready = metric(data, "yrcache_engine_ssd_io_concurrency", 'op="write"') == 0
        if ready:
            print(f"{backend}: fill writes complete ({n * length} input tokens)")
            break
    except (OSError, ValueError) as exc:
        reason = str(exc)
    time.sleep(2)
else:
    sys.exit(f"{backend}: fill not verified after {timeout}s ({reason}); see {evidence}")
PY
    CLIENT_PID=$!
    wait "$CLIENT_PID"
    CLIENT_PID=
}



# 打印用法、可选参数和结果目录。
usage() {
    cat <<'HELP'
用法
  bash run.sh [选项]

  默认按 CASES_TO_RUN 的编号顺序执行，每个 Case 先测 LMCache，再测 YRCache。

选项
  --case <编号列表>   按指定顺序运行，例如 1 或 1,2。
  --backend <名称>    只测试指定后端，可选 lmcache 或 yrcache。
  --measure-only-from <上次结果目录>
                      复用上次完整运行保留的 SSD 缓存，只执行测量轮，结果另存。
                      支持 Case 1、2、3、4、7、10。默认从执行列表中选择来源批次已有的 SSD 重放用例。
  --verify            执行各 Case 的验收并采集所需指标。默认仅运行负载、记录性能。
  --dry-run           校验来源和配置，预览压测命令与执行顺序。
  --cleanup-cache     停服后清理本次创建的 KV 缓存，默认保留。不能与只测量同时使用。

  -h, --help          显示帮助。

只复测指定的 Case
  bash run.sh --case 1,2 --measure-only-from /tmp/2026_12_07_20_43_perf_test-result

默认结果目录
  /tmp/<实际启动时间>_perf_test-result/
  run.log 按行保存带时间戳的终端输出和报错。
HELP
}

# 输出错误原因并以非零状态退出。
die() {
    STEP_ERROR=$*
    if [[ -n ${BATCH_LOGGER_PID:-} ]]; then
        printf '%s\n' "$STEP_ERROR" >&2
    else
        timestamp_terminal_lines <<< "$STEP_ERROR" >&2
    fi
    exit 1
}

# 根据模型结构和本轮 vLLM 的实际 KV 精度，计算每个 token 的 K+V 字节数。
kv_bytes_per_token() {
    "$PYTHON" - "$MODEL_DIR/config.json" "$BACKEND_DIR/logs/$1.vllm.log" "$1" "${2:-}" <<'PY'
import contextlib
import json
import re
import sys
from pathlib import Path

config_path, log_path, phase, source_dtype = sys.argv[1:]
config = json.loads(Path(config_path).read_text())
config = config.get("text_config") or config
with open(log_path, errors="replace") as log:
    engine = next((line for line in log if "Initializing a V1 LLM engine" in line), "")

def setting(name):
    match = re.search(rf"(?:with config: |, ){name}=['\"]?([\w.]+)", engine)
    if not match:
        sys.exit(f"无法从 {log_path} 确认 vLLM 运行时的 {name}")
    return match[1].removeprefix("torch.")

model_dtype, cache_dtype = setting("dtype"), setting("kv_cache_dtype")
# 压缩、分层或带旁路量化元数据的布局需要按其存储格式计算。
if (config.get("kv_lora_rank") or
        any(kind != "full_attention" for kind in config.get("layer_types") or []) or
        cache_dtype not in {"auto", "half", "float16", "bfloat16", "float", "float32",
                            "int8", "fp8", "fp8_e4m3", "fp8_e5m2", "fp8_inc"}):
    sys.exit(f"当前 KV 布局无法用统一 K/V 公式计算，请核对 {config_path} 和 {log_path}")

layers = config["num_hidden_layers"]
heads = config["num_attention_heads"]
kv_heads = config.get("num_key_value_heads", heads)
head_dim = config.get("head_dim") or config.get("hidden_size_per_head")
if head_dim is None:
    head_dim, remainder = divmod(config["hidden_size"], heads)
    if remainder:
        sys.exit(f"无法从 {config_path} 确定 head_dim")
if min(layers, kv_heads, head_dim) <= 0:
    sys.exit(f"{config_path} 中 KV 维度无效")

# stdout 只返回整数给 Bash；依赖库日志和计算明细都进入本后端的 run.log。
with contextlib.redirect_stdout(sys.stderr):
    from vllm.utils.torch_utils import get_dtype_size, get_kv_cache_torch_dtype
    element_bytes = get_dtype_size(get_kv_cache_torch_dtype(cache_dtype, model_dtype))
effective = model_dtype if cache_dtype == "auto" else cache_dtype
aliases = {"half": "float16", "float": "float32"}
if source_dtype and aliases.get(effective, effective) != aliases.get(source_dtype, source_dtype):
    sys.exit(f"来源填充轮和本次测量的 KV 精度不一致：{source_dtype} → {effective}")
size = 2 * layers * kv_heads * head_dim * element_bytes
print(f"[{phase}] KV_BYTES_PER_TOKEN={size} B ({size / 1024:g} KiB), "
      f"2 × {layers} layers × {kv_heads} KV heads × {head_dim} head_dim × {element_bytes} B, "
      f"model_dtype={model_dtype}, kv_cache_dtype={cache_dtype}, effective_kv_dtype={effective}",
      file=sys.stderr)
print(size)
PY
}

# 按后端选择配置文件名和指标地址，将 Case 指定的盘号解析为挂载点。
select_case_backend() {
    local disks
    if [[ $1 == lmcache ]]; then
        disks=$LM_DISK_IDS
        TIER_URL=http://127.0.0.1:18080/metrics
        CONFIG_NAME=lmcache.args
    else
        disks=$YR_DISK_IDS
        TIER_URL=http://127.0.0.1:39098/metrics
        CONFIG_NAME=yrcache.yaml
    fi
    case $disks in
        '[]') DISK_ID=; DISK_ROOT=; return 0 ;;
        *,*)  die "Case $CASE_ID / $1 配置了 ${disks}；当前版本仅支持单盘" ;;
    esac
    [[ $disks =~ ^\[(0|[1-9][0-9]*)\]$ ]] || die "Case $CASE_ID / $1 的盘号列表无效：$disks"
    DISK_ID=${BASH_REMATCH[1]}
    DISK_ROOT=${DISK_MOUNTS[$DISK_ID]:-}
    [[ $DISK_ROOT == /* ]] || die "请在 DISK_MOUNTS 中为盘 $DISK_ID 配置绝对挂载路径"
}

# 定位保留的 SSD 缓存。仅 --verify 额外核对填充轮的验收证据。
load_measure_source() {
    local backend=$1 context source_data
    local -a values
    context="Case $CASE_ID / $backend 来源 $MEASURE_SOURCE"
    SOURCE_FILL_DIR="$MEASURE_SOURCE/case$CASE_ID/$backend/fill"
    source_data=$("$PYTHON" - "$MEASURE_SOURCE" "$CASE_ID" "$backend" "$DISK_ID" "$DISK_ROOT" \
        "$MODEL_DIR" "$MODEL_NAME" "$TP" "$CHUNK_SIZE" "$REQUESTS" "$INPUT_TOKENS" \
        "$OUTPUT_TOKENS" "$CONCURRENCY" "$SEED" "$verify" 2>&1 <<'PY'
import csv
import json
import re
import subprocess
import sys
from pathlib import Path

batch, case_id, backend, disk_id, mount_name, model_dir, model_name = sys.argv[1:8]
tp, chunk, n, inputs, outputs, parallel, seed, verify = map(int, sys.argv[8:])
batch = Path(batch)
root = batch / f"case{case_id}" / backend
config, fill, logs = root / "config", root / "fill", root / "logs"

def require(ok, message):
    if not ok:
        raise ValueError(message)

def settings(path):
    return dict(line.split("=", 1) for line in path.read_text().splitlines() if "=" in line)

def check_fields(actual, expected, path):
    for key, value in expected.items():
        require(actual.get(key) == value, f"{path} 的 {key} 不匹配（来源 {actual.get(key)!r}，需要 {value!r}）")

def check_source():
    options = batch / "run-options.txt"
    flags = settings(options) if options.exists() else None
    if flags is not None:
        require(flags.get("cleanup_cache") != "1", "来源批次启用了 --cleanup-cache，请提供保留 SSD 缓存的完整运行批次")
        require(flags.get("cleanup_cache") == "0" and flags.get("run_mode") == "full",
                f"{options} 未标记为保留缓存的完整运行批次")

    require(root.is_dir(), f"缺少所选 Case/后端的来源目录 {root}")
    run_log = logs / "run.log"
    log = run_log.read_text(errors="replace") if run_log.is_file() else ""
    cleanup_markers = ("已清理本次 KV 缓存：", "服务停止异常，保留缓存：",
                       "缓存目录或挂载点已变化，跳过删除：", "缓存目录含挂载点，跳过删除：")
    require(not any(marker in log for marker in cleanup_markers),
            "来源批次使用了 --cleanup-cache，请提供保留 SSD 缓存的完整运行批次")

    env_file = config / "environment.txt"
    env = settings(env_file)
    check_fields(env, dict(case=case_id, backend=backend, model=model_dir, tp=str(tp), disk_id=disk_id), env_file)
    if "chunk_size" in env:
        check_fields(env, dict(chunk_size=str(chunk)), env_file)
    cache = Path(env["cache_dir"])

    mount = Path(mount_name).resolve()
    require(subprocess.run(["mountpoint", "-q", "--", str(mount)]).returncode == 0, f"缓存盘未挂载：{mount}")
    require(cache.is_absolute() and cache.parent == mount and not cache.is_symlink(),
            f"{cache} 必须是挂载点 {mount} 的真实直属子目录")
    require(cache.is_dir(), f"来源缓存目录不存在：{cache}")
    require(next(cache.iterdir(), None) is not None, f"来源缓存目录为空：{cache}")
    require(f"已保留本次 KV 缓存：{cache}" in log.splitlines(),
            f"{run_log} 缺少后端结束时的缓存保留记录，暂不能复用 {cache}")
    require("did not stop gracefully" not in log and "停止服务失败。" not in log,
            f"{run_log} 记录了停服失败，无法确认 {cache} 可复用")
    info = cache.stat()
    identity = f"{info.st_dev}:{info.st_ino}"
    manifest = config / "cache-disks.tsv"
    if manifest.exists() or flags is not None:
        with manifest.open(newline="") as stream:
            disks = list(csv.DictReader(stream, delimiter="\t"))
        require(len(disks) == 1, f"{manifest}：当前 Case 需要 1 块 SSD，来源记录了 {len(disks)} 块")
        check_fields(disks[0], dict(disk_id=disk_id, mount=str(mount), cache_dir=str(cache), device_inode=identity), manifest)

    if not verify:
        return cache, identity
    try:
        return cache, identity, *verified_fill(cache, log)
    except (OSError, KeyError, ValueError, TypeError) as exc:
        if flags is not None and flags.get("verify") == "0":
            raise ValueError(f"{exc}。来源批次未启用 --verify，请选择保留完整填充验收记录的批次") from exc
        raise

def verified_fill(cache, log):
    import sqlite3
    if backend == "lmcache":
        cfg = config / "lmcache.args"
        args = settings(cfg)
        require(args.get("--chunk-size") == str(chunk), f"{cfg} 的 chunk 大小与当前配置不同")
        adapter = json.loads(args["--l2-adapter"])
        check_fields(adapter, dict(type="fs_native", base_path=str(cache), persist_enabled=True), cfg)
        require(any(p.is_file() and p.stat().st_size for p in cache.glob("*.data")), f"{cache} 缺少 LMCache 数据文件")
    else:
        import yaml
        cfg = config / "yrcache.yaml"
        try:
            source_cfg = yaml.safe_load(cfg.read_text())
        except yaml.YAMLError as exc:
            raise ValueError(f"无法解析 {cfg}：{exc}") from exc
        disk = source_cfg["local_disk_cache_config"]
        require(source_cfg["chunk_size"] == chunk and disk["enable_local_disk_cache"]
                and [d.rsplit(":", 1)[0] for d in disk["local_disks"]] == [str(cache)],
                f"{cfg} 中的 chunk 或本地盘配置与当前 Case 不一致")
        for rank in range(tp):
            worker = cache / f"worker_id_{rank}"
            for pattern in ("data_files/*.dat", "index_cache.snapshot.[01]"):
                require(any(p.is_file() and p.stat().st_size for p in worker.glob(pattern)),
                        f"{worker} 缺少非空的 {pattern}")

    chunks = n * ((inputs + chunk - 1) // chunk)
    require(f"{backend}: fill writes drained; checkpoint/data ready for replay ({chunks} expected prompt chunks)" in log.splitlines(),
            f"{logs / 'run.log'} 未确认本轮填充 KV 已持久化")
    snapshots = [fill / "persistence.prom"]
    if backend == "yrcache":
        snapshots += [fill / f"persistence.rank{i}.prom" for i in range(1, tp)]
    for p in snapshots:
        require(p.is_file() and p.stat().st_size, f"缺少持久化记录 {p}")
    kv = re.search(r"^\[fill\] KV_BYTES_PER_TOKEN=(\d+) B\b[^\n]*effective_kv_dtype=([\w.]+)\s*$", log, re.M)
    require(kv is not None and int(kv[1]) > 0, f"{logs / 'run.log'} 缺少填充轮 KV 大小或实际精度")

    reports = list(fill.rglob("benchmark_summary.json"))
    require(len(reports) == 1, f"{fill} 需要一份 EvalScope 填充报告，实际 {len(reports)} 份")
    report = reports[0]
    check_fields(json.loads(report.read_text()), {"Total Requests": n, "Success Requests": n, "Failed Requests": 0,
                                                "Concurrency": parallel}, report)
    args = report.with_name("benchmark_args.json")
    check_fields(json.loads(args.read_text()),
                 dict(api="openai", model=model_name, tokenizer_path=model_dir, dataset="random", stream=True,
                      seed=seed, number=n, parallel=parallel, min_prompt_length=inputs, max_prompt_length=inputs,
                      min_tokens=outputs, max_tokens=outputs, prefix_length=0, dataset_offset=0), args)
    db = report.with_name("benchmark_data.db").resolve(strict=True)
    wal = db.with_name(db.name + "-wal")
    require(not wal.exists() or wal.stat().st_size == 0, f"{db} 还有未合并的 WAL，无法只读确认最终记录")
    try:
        with sqlite3.connect(db.as_uri() + "?mode=ro&immutable=1", uri=True) as conn:
            counts = conn.execute("SELECT count(*), sum(success=1 AND is_stream=1 AND prompt_tokens=? AND completion_tokens=?) FROM result",
                                  (inputs, outputs)).fetchone()
            require(counts == (n, n), f"{db} 的逐请求成功数或 token 数与填充报告不符")
    except sqlite3.Error as exc:
        raise ValueError(f"无法核对填充请求记录 {db}：{exc}") from exc
    return kv[1], kv[2]

try:
    print(*check_source(), sep="\n")
except (OSError, KeyError, ValueError, TypeError, ImportError) as exc:
    sys.exit(str(exc))
PY
    ) || die "$context：$source_data"
    mapfile -t values <<< "$source_data"
    SOURCE_CACHE_DIR=${values[0]}
    SOURCE_CACHE_ID=${values[1]}
    SOURCE_KV_BYTES=${values[2]:-}
    SOURCE_KV_DTYPE=${values[3]:-}
}

# 把 Case 参数写入 LMCache 启动参数或 YRCache YAML，校验实际启用的缓存层。
render_config() {
    "$PYTHON" - "$SCRIPT_DIR/${1}_config.template" "$DISK_DIR" "$CHUNK_SIZE" \
        "$DRAM_GIB" "$LM_WORKERS" "$YR_MAX_GIB" "$YR_RESERVE_GIB" "$YR_WORKERS" "$TP" <<'PY'
import json
import re
import sys
from pathlib import Path
import yaml

template, disk, chunk, dram, lm_workers, yr_max, yr_reserve, yr_workers, tp = sys.argv[1:]
disks = [disk + ":100"] if disk else []
values = dict(CHUNK_SIZE=chunk, TP=tp, DRAM_GIB=dram, LM_WORKERS=lm_workers,
              YR_MAX_GIB=yr_max, YR_RESERVE_GIB=yr_reserve, YR_WORKERS=yr_workers,
              SSD_ENABLED="true" if disk else "false", DISK_PATH_JSON=json.dumps(disk),
              DISK_LIST=json.dumps(disks))
source = Path(template).read_text()
lm = Path(template).name.startswith("lmcache")
if lm and not disk:
    source = "".join(line for line in source.splitlines(keepends=True) if not line.startswith("--l2-"))
rendered = re.sub(r"@([A-Z_]+)@", lambda m: values[m[1]], source)
if lm:
    adapters = [json.loads(line.partition("=")[2]) for line in rendered.splitlines()
                if line.startswith("--l2-adapter=")]
    if [a["base_path"] for a in adapters] != ([disk] if disk else []):
        sys.exit("LMCache 本地盘配置与当前 Case 不一致")
else:
    if ":" in disk:
        sys.exit("YRCache 本地盘路径不能包含冒号")
    cfg = yaml.safe_load(rendered)["local_disk_cache_config"]
    if cfg["enable_local_disk_cache"] != bool(disk) or cfg["local_disks"] != disks:
        sys.exit("YRCache 本地盘配置与当前 Case 不一致")
sys.stdout.write(rendered)
PY
}

# 准备本轮缓存目录，渲染后端配置，并记录缓存来源和运行环境。
prepare_case_backend() {
    local backend=$1 cfg="$BACKEND_DIR/config" disk_identity
    cd -- "$BACKEND_DIR"
    DISK_DIR=
    if [[ -n $DISK_ROOT ]]; then
        DISK_ROOT=$(realpath -e -- "$DISK_ROOT")
        mountpoint -q -- "$DISK_ROOT" || die "缓存盘挂载点不可用：$DISK_ROOT"
        if [[ -n ${MEASURE_SOURCE:-} ]]; then
            DISK_DIR=$SOURCE_CACHE_DIR
            # 锁住借用目录直到本后端结束，并核对打开的目录与来源清单的身份。
            exec 8<"$DISK_DIR" || die "无法打开 Case $CASE_ID / $backend 的来源缓存：$DISK_DIR"
            flock -n 8 || die "Case $CASE_ID / $backend 的来源缓存正在使用：$DISK_DIR"
            disk_identity=$(stat -Lc '%d:%i' -- /proc/self/fd/8)
            [[ ! -L $DISK_DIR && $disk_identity == "$SOURCE_CACHE_ID" &&
               $(stat -c '%d:%i' -- "$DISK_DIR") == "$disk_identity" ]] ||
                die "Case $CASE_ID / $backend 的来源缓存目录已变化：$DISK_DIR"
            printf '复用来源缓存 %s\n' "$DISK_DIR"
            if (( verify )); then printf '来源填充请求记录 %s\n' "$SOURCE_FILL_DIR"; fi
        else
            DISK_DIR=$(mktemp -d -- "$DISK_ROOT/${BATCH_DIR##*/}-case${CASE_ID}-$backend.XXXXXX")
            CREATED_CACHE_ID=$(stat -c '%d:%i' -- "$DISK_DIR")
            disk_identity=$CREATED_CACHE_ID
        fi
        # 每块缓存盘单独记录一行；当前带盘 Case 每个后端使用一块盘。
        printf 'disk_id\tmount\tcache_dir\tdevice_inode\n%s\t%s\t%s\t%s\n' \
            "$DISK_ID" "$DISK_ROOT" "$DISK_DIR" "$disk_identity" > "$cfg/cache-disks.tsv"
    fi
    render_config "$backend" > "$cfg/$CONFIG_NAME"
    {
        printf 'case=%s\nbackend=%s\nvenv=%s\nmodel=%s\ngpu=%s\ntp=%s\ndisk_id=%s\ncache_dir=%s\n' \
            "$CASE_ID" "$backend" "$VENV" "$MODEL_DIR" "$CASE_GPU_IDS" "$TP" "$DISK_ID" "$DISK_DIR"
        printf 'model_name=%s\nfill_profile=%s\nchunk_size=%s\nrequests=%s\ninput_tokens=%s\noutput_tokens=%s\nconcurrency=%s\nseed=%s\n' \
            "$MODEL_NAME" "${fill_profile:-}" "$CHUNK_SIZE" "$REQUESTS" "$INPUT_TOKENS" "$OUTPUT_TOKENS" "$CONCURRENCY" "$SEED"
        if [[ -n ${MEASURE_SOURCE:-} ]]; then
            printf 'source_batch=%s\n' "$MEASURE_SOURCE"
            if (( verify )); then printf 'source_fill_dir=%s\n' "$SOURCE_FILL_DIR"; fi
        fi
        "$PYTHON" -c 'import importlib.metadata as m, sys
print("python=" + sys.version.split()[0])
for name in ("evalscope", "vllm", sys.argv[1]):
    try:
        version = m.version(name)
    except m.PackageNotFoundError:
        version = "unknown"
    print(name + "=" + version)' "$backend"
        if [[ -n $DISK_DIR ]]; then df -hT -- "$DISK_DIR"; fi
    } > "$cfg/environment.txt"
}

# 按 Shell 转义规则打印命令，方便复制执行。
save_command() { printf '%q ' "$@"; printf '\n'; }

# 打印指定阶段和业务模型的 EvalScope 命令。
preview_evalscope() {
    local backend=$1 phase=$2 profile=$3
    local -a EVAL_CMD
    "$profile" "$phase" "本批结果目录/case$CASE_ID/$backend/$phase"
    save_command "${EVAL_CMD[@]}"
}

# 按指定业务模型执行一轮 EvalScope，日志与报告按阶段保存。
run_evalscope() {
    local phase=$1 profile=$2 args rc=0
    local -a EVAL_CMD
    "$profile" "$phase" "$BACKEND_DIR/$phase"
    # 前三项是 Python、EvalScope 和 perf 子命令，后面是本轮实际参数。
    printf -v args '%q ' "${EVAL_CMD[@]:3}"
    EVALSCOPE_LABEL="$STEP Case $CASE_ID / $backend / $phase"
    EVALSCOPE_ARGS_LINE="EvalScope 参数（$profile） ${args% }"
    EVALSCOPE_STARTED=$EPOCHSECONDS
    launch_service CLIENT_PID "$BACKEND_DIR/logs/$phase.evalscope.log" "${EVAL_CMD[@]}"
    wait "$CLIENT_PID" || rc=$?
    log_evalscope_end "$rc"
    # 异常退出时保留 PID，供收尾流程检查并停止残留的客户端进程组。
    if (( rc == 0 )); then CLIENT_PID=; fi
    return "$rc"
}

# 进程退出后，先记录时间与退出码，下一行记录完整的 EvalScope 参数。
log_evalscope_end() {
    local rc=$1 end=$EPOCHSECONDS elapsed summary
    elapsed=$((end - EVALSCOPE_STARTED))
    printf -v summary '[%(%F %T)T] %s 开始时间 %(%F %T)T - 结束时间 %(%F %T)T，耗时 %02d:%02d:%02d，退出码 %d' \
        "$end" "$EVALSCOPE_LABEL" "$EVALSCOPE_STARTED" "$end" \
        "$((elapsed / 3600))" "$((elapsed / 60 % 60))" "$((elapsed % 60))" "$rc"
    EVALSCOPE_STARTED=
    printf '%s\n' "$summary" "$EVALSCOPE_ARGS_LINE" >&2
    printf '%s\n' "$summary" "$EVALSCOPE_ARGS_LINE" >&3 || :
}

# 保存指定轮次开始前或结束后的 vLLM 和后端指标。
snapshot_metrics() {
    local phase=$1 when=$2 endpoint source file
    if [[ $backend == lmcache && -n $DISK_DIR && ${TRACK_SSD_READS:-0} == 1 ]]; then
        local device_id
        device_id=$(stat -c '%Hd:%Ld' -- "$DISK_DIR") || device_id=
        awk '{print $3}' "/sys/dev/block/$device_id/stat" > "$BACKEND_DIR/$phase/$when.disk-read-sectors" || :
    fi
    for source in vllm backend; do
        endpoint="$BASE_URL/metrics"
        [[ $source != backend ]] || endpoint=$TIER_URL
        file="$BACKEND_DIR/$phase/$when.$source.prom"
        if ! curl --noproxy '*' -fsS --max-time 8 "$endpoint" > "$file"; then
            # 空快照由验收步骤标为未验证。性能原始报告仍应保留。
            : > "$file"
            printf '未取得指标 %s\n' "$endpoint" >&2
        fi
    done
}

LM_PID=
VLLM_PID=
CLIENT_PID=

# 在独立进程组启动命令，记录 PID、命令行和本轮日志。
launch_service() {
    local pid_var=$1 log=$2
    shift 2
    printf '%q ' "$@" > "${log%.log}.command"
    printf '\n' >> "${log%.log}.command"
    set +m  # setsid can exec directly; $! stays the service and process-group ID.
    (
        cd -- "${log%/*}" || exit 1
        exec setsid -- "$@"
    ) 3>&- </dev/null > "$log" 2>&1 &
    printf -v "$pid_var" '%s' "$!"
}

# 轮询服务接口直至就绪，指定模型时同时核对模型名。
wait_service() {
    local pid=$1 url=$2 log=$3 model=${4:-} body deadline=$((SECONDS + ${START_TIMEOUT:-900}))
    while (( SECONDS < deadline )) && kill -0 "$pid" 2>/dev/null; do
        if [[ $url == tcp://127.0.0.1:* ]]; then
            # LMCache 通过本机 RPC 端口就绪，启动不依赖指标接口。
            if (: <"/dev/tcp/127.0.0.1/${url##*:}") 2>/dev/null; then return 0; fi
        elif body=$(curl --noproxy '*' -fsS --max-time 4 "$url" 2>/dev/null); then
            if [[ -z $model ]] || "$PYTHON" -c '
import json, sys
ids = [entry.get("id") for entry in json.load(sys.stdin).get("data", [])]
sys.exit(0 if sys.argv[1] in ids else 1)
' "$model" <<< "$body" 2>/dev/null; then
                return 0
            fi
        fi
        sleep 2
    done
    printf 'Startup failed or timed out: %s. See %s\n' "$url" "$log" >&2
    tail -n 12 "$log" >&2
    return 1
}

# 启动所选后端的 vLLM 并等待就绪；LMCache 另需先启动缓存服务。
start_services() {
    local backend=$1 phase=$2 logs="$BACKEND_DIR/logs" port sockets connector
    local -a ports=("$API_PORT") lm_args=() vllm_env=() numa=() lm_env=()
    local export_dir="$logs/$phase.prometheus"
    local -a service_env=(env -u PYTHONPATH -u LMCACHE_ROOT PYTHONNOUSERSITE=1
        "CUDA_VISIBLE_DEVICES=$CASE_GPU_IDS")
    local -a serve=("$PYTHON" "$VENV/bin/vllm" serve "$MODEL_DIR"
        --max-model-len auto --port "$API_PORT" --served-model-name "$MODEL_NAME"
        --tensor-parallel-size "$TP")
    if (( TP > 1 )); then serve+=(--disable-custom-all-reduce); fi
    if (( verify )) && [[ ${PROMPT_TOKEN_DETAILS:-0} == 1 ]]; then serve+=(--enable-prompt-tokens-details); fi

    case "$backend" in
        lmcache)
            ports+=(5555)
            if (( verify )); then ports+=(18080); fi
            connector='{"kv_connector":"LMCacheMPConnector","kv_role":"kv_both","kv_connector_module_path":"lmcache.integration.vllm.lmcache_mp_connector","kv_connector_extra_config":{"lmcache.mp.host":"127.0.0.1","lmcache.mp.port":5555,"lmcache.mp.mp_transfer_mode":"lmcache_driven"}}'
            vllm_env+=(PYTHONHASHSEED=0 PYTHONUNBUFFERED=1)
            ;;
        yrcache)
            ports+=(5555 5556 5557 8500 8702)
            if (( verify )); then ports+=(39098); fi
            connector='{"kv_connector":"YRCacheConnector","kv_role":"kv_both","kv_connector_module_path":"yrcache.integration.vllm.yrcache_connector"}'
            vllm_env+=("YRCACHE_CONFIG_FILE=$BACKEND_DIR/config/yrcache.yaml"
                LLM_USE_MODELSCOPE=True YRCACHE_LOG_LEVEL=INFO)
            serve+=(--no-enable-prefix-caching --trust-remote-code)
            ;;
        *) printf 'Unknown backend: %s\n' "$backend" >&2; return 1 ;;
    esac

    mkdir -p "$export_dir"
    for port in "${ports[@]}"; do
        sockets=$(ss -Hltn "sport = :$port") || return 1
        if [[ -n $sockets ]]; then
            printf 'Port %s is already in use; cannot start %s.\n' "$port" "$backend" >&2
            return 1
        fi
    done

    if [[ $backend == lmcache ]]; then
        mapfile -t lm_args < "$BACKEND_DIR/config/lmcache.args" || return 1
        # 部分前缀测试按请求核对 LMCache 实际取回块数。
        if (( verify )) && [[ -n ${LM_RETRIEVAL_LOG:-} ]]; then lm_env+=("LMCACHE_LOG_LEVEL=$LM_RETRIEVAL_LOG"); fi
        if (( TP == 1 )); then numa=("$NUMACTL_BIN" --cpunodebind=0 --membind=0); fi
        launch_service LM_PID "$logs/$phase.lmcache.log" "${service_env[@]}" \
            PYTHONHASHSEED=0 OMP_NUM_THREADS=4 "${lm_env[@]}" "${numa[@]}" \
            "$PYTHON" "$VENV/bin/lmcache" server "${lm_args[@]}"
        wait_service "$LM_PID" tcp://127.0.0.1:5555 "$logs/$phase.lmcache.log" || return 1
    fi

    launch_service VLLM_PID "$logs/$phase.vllm.log" "${service_env[@]}" \
        "PROMETHEUS_MULTIPROC_DIR=$export_dir" "${vllm_env[@]}" \
        "${serve[@]}" --kv-transfer-config "$connector"
    wait_service "$VLLM_PID" "$BASE_URL/v1/models" "$logs/$phase.vllm.log" "$MODEL_NAME"
}

# 检查进程组中是否还有非僵尸进程。
group_has_live_processes() {
    ps -eo pgid=,stat= | awk -v group="$1" '$1 == group && $2 !~ /^Z/ {alive=1} END {exit !alive}'
}

# 停止进程组；需要记录客户端退出码时，通过第二个参数指定的变量返回。
stop_service() {
    local pid=$1 deadline stop_rc=0 process_rc=0
    [[ -n $pid ]] || return 0
    # Signal the parent first so it can finish checkpointing and shut down its workers.
    kill -TERM "$pid" 2>/dev/null || true
    deadline=$((SECONDS + ${STOP_TIMEOUT:-180}))
    while group_has_live_processes "$pid"; do
        if (( SECONDS >= deadline )); then
            printf 'Service group %s did not stop gracefully. Ending the run.\n' "$pid" >&2
            kill -TERM -- "-$pid" 2>/dev/null || true
            sleep 2
            kill -KILL -- "-$pid" 2>/dev/null || true
            stop_rc=1
            break
        fi
        sleep 1
    done
    wait "$pid" 2>/dev/null || process_rc=$?
    if [[ -n ${2:-} ]]; then printf -v "$2" '%d' "$process_rc"; fi
    return "$stop_rc"
}

# 依次停止压测客户端、vLLM 和独立的 LMCache 服务。
stop_services() {
    local status=0 client_rc=0
    stop_service "$CLIENT_PID" client_rc || status=1
    # 中断时主流程还在等 EvalScope。等客户端退出后补记本轮的结束时间和实际退出码。
    if [[ -n $CLIENT_PID && -n ${EVALSCOPE_STARTED:-} ]]; then log_evalscope_end "$client_rc"; fi
    CLIENT_PID=
    stop_service "$VLLM_PID" || status=1
    VLLM_PID=
    stop_service "$LM_PID" || status=1
    LM_PID=
    if (( status )); then STOP_FAILED=1; fi
    return "$status"
}

# 等待填充轮 KV 写入 SSD。超时则报错。
wait_for_persistence() {
    local backend=$1
    setsid -- "$PYTHON" - "$backend" "$TIER_URL" "$DISK_DIR" "$BACKEND_DIR/fill/persistence.prom" \
        "$REQUESTS" "$INPUT_TOKENS" "$CHUNK_SIZE" "$KV_BYTES_PER_TOKEN" "${DRAIN_TIMEOUT:-300}" "$TP" <<'PY' &
import math, sys, time
from pathlib import Path
from urllib.error import URLError
from urllib.request import urlopen

backend, url = sys.argv[1:3]
disk, evidence = map(Path, sys.argv[3:5])
requests, length, chunk, bytes_per_token, timeout, tp = map(int, sys.argv[5:])
tokens = requests * length
chunks = requests * ((length + chunk - 1) // chunk)
deadline = time.monotonic() + timeout

def total(metrics, name, label=None):
    rows = [float(line.rsplit(None, 1)[1]) for line in metrics.splitlines()
            if (line.startswith(name + " ") or line.startswith(name + "{"))
            and (label is None or label in line)]
    return sum(rows) if rows else math.nan

def ready(metrics, rank):
    if backend == 'lmcache':
        submitted = total(metrics, 'lmcache_mp_l2_store_submitted_objects_chunks_total')
        completed = total(metrics, 'lmcache_mp_l2_store_completed_objects_chunks_total')
        return completed == submitted and completed >= chunks * tp and sum(1 for _ in disk.glob('*.data')) >= chunks * tp

    if not (total(metrics, 'yrcache_engine_worker_queue_pending') == 0
            and total(metrics, 'yrcache_engine_ssd_io_concurrency', 'op="write"') == 0
            and total(metrics, 'yrcache_client_store_tokens_total') >= tokens
            and total(metrics, 'yrcache_ssd_used_bytes') >= tokens * bytes_per_token // tp):
        return False
    worker = disk / f"worker_id_{rank}"
    data_files = [p.stat() for p in (worker / 'data_files').glob('*.dat')]
    if not data_files or sum(f.st_size for f in data_files) < tokens * bytes_per_token // tp:
        return False
    latest_write = max(f.st_mtime_ns for f in data_files)
    for snapshot in worker.glob('index_cache.snapshot.[01]'):
        if snapshot.stat().st_mtime_ns < latest_write:
            continue
        # 已落盘且 checkpoint 跟上数据写入；最终命中由重启后的取回记录验证。
        if snapshot.stat().st_size > 0:
            return True
    return False

reason = "pending writes or insufficient persisted chunks"
while time.monotonic() < deadline:
    try:
        ranks = range(tp) if backend == "yrcache" else (0,)
        complete = []
        for rank in ranks:
            rank_url = url.replace(":39098/", f":{39098 + rank}/") if rank else url
            with urlopen(rank_url, timeout=5) as response:
                metrics = response.read().decode()
            path = evidence.with_name(f"persistence.rank{rank}.prom") if rank else evidence
            path.write_text(metrics)
            complete.append(ready(metrics, rank))
        if all(complete):
            print(f"{backend}: fill writes drained; checkpoint/data ready for replay ({chunks} expected prompt chunks)")
            break
    except (OSError, URLError, ValueError) as error:
        reason = str(error)
    time.sleep(2)
else:
    sys.exit(f"{backend}: persistence unverified after {timeout}s ({reason}); see {evidence} and {disk}")
PY
    CLIENT_PID=$!
    wait "$CLIENT_PID"
    CLIENT_PID=
}

# 执行分析步骤，保留结构化结果和退出码，供后端退出时写入 CSV。
record_step_result() {
    local fields rc=0
    fields=$("$PYTHON" - "$@") || rc=$?
    if [[ -n $fields ]]; then RESULT_PARTS+=("$fields"); fi
    if (( rc )) && [[ -n $fields ]]; then
        local detail
        if detail=$("$PYTHON" -c 'import json, sys
r = json.loads(sys.argv[1])
print(r["status"])
print(r["reason"])' "$fields"); then
            STEP_STATUS=${detail%%$'\n'*}
            STEP_ERROR=${detail#*$'\n'}
        fi
    fi
    return "$rc"
}

# 汇总指定轮次的 EvalScope 请求数、延迟和吞吐量。
summarize_performance() {
    local min_output=$OUTPUT_TOKENS
    if [[ $measure_profile == evalscope_2 ]]; then min_output=$MIN_OUTPUT_TOKENS; fi
    record_step_result "$BACKEND_DIR/$1" "$REQUESTS" "$verify" "$min_output" "$OUTPUT_TOKENS" <<'PY'
import json
import math
import sys
from pathlib import Path

phase_dir = Path(sys.argv[1])
expected_requests = int(sys.argv[2])
verify = sys.argv[3] == "1"
min_output, max_output = map(int, sys.argv[4:6])
single_token_output = min_output == max_output == 1
row = {}
try:
    files = list(phase_dir.rglob("benchmark_summary.json"))
    if len(files) != 1:
        raise ValueError(f"{phase_dir.name}: expected one EvalScope summary, found {len(files)}")
    report = json.loads(files[0].read_text())
    missing = []
    for field, key in ((phase_dir.name + "_success", "Success Requests"),
                       (phase_dir.name + "_failed", "Failed Requests"),
                       ("avg_ttft_ms", "Avg TTFT (ms)"), ("avg_tpot_ms", "Avg TPOT (ms)"),
                       ("output_throughput_tok_s", "Output Throughput (tok/s)"),
                       ("total_throughput_tok_s", "Total Throughput (tok/s)")):
        value = report.get(key)
        if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value):
            row[field] = value
            # 固定输出一个 token 时没有相邻输出 token 的时间间隔。
            if single_token_output and field == "avg_tpot_ms" and value == 0:
                continue
            if verify and field in ("avg_ttft_ms", "avg_tpot_ms", "output_throughput_tok_s",
                                    "total_throughput_tok_s") and value <= 0:
                missing.append(key)
        else:
            missing.append(key)
    if verify:
        counts = tuple(report[key] for key in ("Total Requests", "Success Requests", "Failed Requests"))
        if counts != (expected_requests, expected_requests, 0):
            row.update(status="FAIL", reason=f"{phase_dir.name}: expected {expected_requests} successful requests, "
                       f"got {counts[1]} successes and {counts[2]} failures")
    if missing:
        raise ValueError("EvalScope fields unavailable or invalid: " + ", ".join(missing))
except (OSError, KeyError, TypeError, ValueError, AttributeError) as exc:
    if verify:
        if "status" not in row:
            row.update(status="UNVERIFIED", reason=str(exc))
    else:
        # 部分版本缺少性能字段，保留已读到的值和原报告。
        row["performance_note"] = str(exc)
        print(f"性能汇总提示：{exc}", file=sys.stderr)
print(json.dumps(row))
sys.exit(1 if "status" in row else 0)
PY
}

# 核对重放用例的请求完整性。传入参考轮次时，同时比对两轮输入。
check_replay_requests() {
    record_step_result "$BACKEND_DIR" "$REQUESTS" "$INPUT_TOKENS" "$OUTPUT_TOKENS" "$CONCURRENCY" "${SOURCE_FILL_DIR:-}" "$@" <<'PY'
import hashlib
import json
import sqlite3
import sys
from pathlib import Path

root = Path(sys.argv[1])
n, input_len, output_len, concurrency = map(int, sys.argv[2:6])
source_fill = sys.argv[6]
stage, *reference = sys.argv[7:]
row = {}

class Failed(Exception):
    """The recorded workload differs from the case configuration."""

def workload(stage, path):
    files = list(path.rglob("benchmark_summary.json"))
    if len(files) != 1:
        raise ValueError(f"{stage}: expected one EvalScope summary, found {len(files)}")
    report = json.loads(files[0].read_text())
    good, bad = report["Success Requests"], report["Failed Requests"]
    row[stage + "_success"], row[stage + "_failed"] = good, bad
    if (report["Total Requests"], good, bad) != (n, n, 0):
        raise Failed(f"{stage}: expected {n} successes, got {good} successes and {bad} failures")
    if report["Concurrency"] != concurrency:
        raise Failed(f"{stage}: EvalScope concurrency differs from the configured workload")
    db = files[0].with_name("benchmark_data.db").resolve()
    # 对已结束的来源数据库使用 immutable 读取，避免在旧结果目录创建辅助文件。
    uri = db.as_uri() + ("?mode=ro&immutable=1" if stage == "source_fill" else "?mode=ro")
    with sqlite3.connect(uri, uri=True) as conn:
        prompts = []
        for request, ok, stream, prompt, output in conn.execute(
            "SELECT request, success, is_stream, prompt_tokens, completion_tokens FROM result"
        ):
            if (ok, stream, prompt, output) != (1, 1, input_len, output_len):
                raise Failed(f"{stage}: individual request status, stream or token counts differ")
            data = json.dumps(json.loads(request)["messages"], ensure_ascii=False, sort_keys=True)
            prompts.append(hashlib.sha256(data.encode()).digest())
    if len(prompts) != n or len(set(prompts)) != n:
        raise Failed(f"{stage}: expected {n} distinct prompts, got {len(set(prompts))}/{len(prompts)}")
    return set(prompts)

try:
    prompts = workload(stage, root / stage)
    if reference:
        previous = workload("source_fill", Path(source_fill)) if source_fill else workload(reference[0], root / reference[0])
        if prompts != previous:
            raise Failed("measured prompts differ from the fill pass")
except Failed as exc:
    row.update(status="FAIL", reason=str(exc))
except (OSError, KeyError, TypeError, ValueError, sqlite3.Error) as exc:
    row.update(status="UNVERIFIED", reason=str(exc))
print(json.dumps(row))
sys.exit(1 if "status" in row else 0)
PY
}

# 检查本轮输入 KV 是否全部从本地盘取回。
# vLLM 信息：metrics，LMCache 信息：metrics，YRCache 信息：YRCache 日志。
check_local_disk_hits() { check_full_hits "$1" "$2" ssd; }

# 检查输入 KV 是否全部从 DRAM 取回。
check_dram_hits() { check_full_hits "$1" "$2" dram; }

# 核对 vLLM 的输入来源，并按后端核对物理取回层和 TP 各分片。
check_full_hits() {
    record_step_result "$1" "$BACKEND_DIR/$2" "$REQUESTS" "$INPUT_TOKENS" "$CHUNK_SIZE" "$3" "$TP" "$KV_BYTES_PER_TOKEN" "$DISK_DIR" <<'PY'
import json
import math
import re
import sys
from pathlib import Path

backend = sys.argv[1]
phase_dir = Path(sys.argv[2])
n, input_len, chunk_size = map(int, sys.argv[3:6])
tier = sys.argv[6]
tp, token_bytes = map(int, sys.argv[7:9])
has_disk = bool(sys.argv[9])
status_key = "dram_hit_status" if tier == "dram" else "local_disk_hit_status"
expected = n * input_len
row = dict(external_tokens="", gpu_hit_tokens="", local_compute_tokens="",
           dram_tokens="", ssd_tokens="", backend_retrievals="", unique_retrieval_requests="")

class Failed(Exception):
    """The observed KV sources contradict full local-disk coverage."""

def snapshots(service):
    pair = []
    for side in ("before", "after"):
        samples = {}
        path = phase_dir / f"{side}.{service}.prom"
        for line in path.read_text().splitlines():
            match = re.fullmatch(r'([\w:]+)(?:\{(.*)\})?\s+(\S+)(?:\s+\d+)?', line)
            if match:
                name, labels, value = match.groups()
                tags = dict(re.findall(r'(\w+)="((?:\\.|[^"\\])*)"', labels or ""))
                samples.setdefault(name, []).append((tags, float(value)))
        if not samples:
            raise ValueError(f"{path.name}: empty metric snapshot")
        pair.append(samples)
    return pair

def metric(snapshot, name, labels):
    vals = [v for tags, v in snapshot.get(name, []) if labels.items() <= tags.items()]
    if any(not math.isfinite(v) for v in vals):
        raise ValueError(f"{name}: invalid counter")
    return sum(vals) if vals else None

def delta(pair, name, *, first_event=False, **labels):
    start, end = [metric(s, name, labels) for s in pair]
    # LMCache creates these OTel counters on their first event. The exporter identity
    # and both complete scrapes are checked before using the fresh-process baseline.
    if start is None and first_event:
        start = 0
    if start is None or end is None or end < start:
        raise ValueError(f"{name} {labels}: counter missing or reset ({start} -> {end})")
    return end - start

def verify_lm(lm, ext, gpu, compute):
    identity = [metric(s, "process_start_time_seconds", {}) for s in lm]
    if identity[0] is None or identity[0] != identity[1]:
        raise ValueError("LMCache process identity missing or changed during measurement")
    def lm_delta(name, **labels):
        return delta(lm, "lmcache_mp_" + name, first_event=True, **labels)
    chunk_metric = "l2_prefetch_load_completed_chunks_total"
    byte_metric = "l2_prefetch_load_bytes_total"
    if (ext, gpu, compute) != (expected, 0, 0):
        source = (f"vLLM 从 LMCache 取回 {ext:,.0f} 个，"
                  f"GPU 本地命中 {gpu:,.0f} 个，本地重算 {compute:,.0f} 个")
        if tier == "ssd":
            try:
                disk_bytes = lm_delta(byte_metric, l2_name="fs_native")
            except ValueError:
                disk_detail = "SSD 实际读取量未验证"
            else:
                row["ssd_tokens"] = disk_bytes / token_bytes
                tokens = row["ssd_tokens"]
                disk_detail = f"SSD 实际读回折合 {int(tokens) if tokens.is_integer() else tokens:,} 个 token"
            raise Failed(f"预期从 SSD 取回 {expected:,} 个输入 token，{disk_detail}。{source}")
        raise Failed(f"预期从 DRAM 取回 {expected:,} 个输入 token。{source}")
    if tier == "ssd":
        chunks = lm_delta(chunk_metric)
        disk_bytes = lm_delta(byte_metric, l2_name="fs_native")
        row["ssd_tokens"] = disk_bytes / token_bytes
        if (chunks != n * ((input_len + chunk_size - 1) // chunk_size) * tp
                or disk_bytes != expected * token_bytes):
            raise Failed(f"LMCache completed SSD reads differ from full input ({chunks} shards / {disk_bytes} bytes)")
        row["dram_tokens"] = 0
    else:
        moved = lm_delta("l0_l1_load_bytes_total")
        if moved != expected * token_bytes:
            raise Failed(f"incomplete LMCache DRAM-to-GPU transfer ({moved} bytes)")
        if has_disk:
            # 首次 SSD 读取才创建 OTel 计数器。缺序列时，用本次专用 Direct I/O 盘的实际读数交叉确认。
            for name, tags in ((chunk_metric, {}), (byte_metric, {"l2_name": "fs_native"})):
                if any(metric(s, "lmcache_mp_" + name, tags) is not None for s in lm) and lm_delta(name, **tags):
                    raise Failed("LMCache performed a disk read during DRAM replay")
            if not all(metric(s, "lmcache_mp_" + byte_metric, {"l2_name": "fs_native"}) is not None for s in lm):
                sectors = [int((phase_dir / f"{side}.disk-read-sectors").read_text()) for side in ("before", "after")]
                if sectors[0] != sectors[1]:
                    raise ValueError("SSD read counter changed; absent LMCache disk-read series cannot isolate the source")
        row["dram_tokens"], row["ssd_tokens"] = expected, 0
    hist = "lmcache_mp_retrieve_total_duration_seconds_count"
    if metric(lm[1], hist, {}) is not None:
        row["backend_retrievals"] = delta(lm, hist, first_event=True)

def verify_yr(ext, gpu):
    log = (phase_dir / "backend.log").read_text(errors="replace")
    get_pattern = (r"Metric of Get sequence batch[^\n]*?total input tokens (\d+),? hit on cpu memory tokens (\d+), "
                   r"hit on local disk tokens (\d+), hit on shared storage tokens (\d+)")
    gets = [tuple(map(int, m)) for m in re.findall(get_pattern, log)]
    per_rank = [dict() for _ in range(tp)]
    for line in log.splitlines():
        match = re.search(r"finished retrieve, req_id ([^,]+), retrieved tokens number:\s*(\d+),"
                          r"[^\n]*?request_tokens:\s*(\d+)", line)
        if not match:
            continue
        worker = re.search(r"Worker_TP(\d+)\b", line)
        if tp > 1 and worker is None:
            raise ValueError("missing tensor-parallel worker ID on YRCache retrieval")
        rank = int(worker[1]) if worker else 0
        req, hit, length = match.groups()
        if rank >= tp or req in per_rank[rank]:
            raise ValueError(f"unexpected worker or repeated YRCache retrieval ({rank}, {req})")
        per_rank[rank][req] = (int(hit), int(length))
    by_id = set(per_rank[0])
    row["unique_retrieval_requests"] = len(by_id)
    row["backend_retrievals"] = sum(map(len, per_rank))
    if not gets or len(by_id) != n or any(set(r) != by_id for r in per_rank):
        raise ValueError("missing Get tier logs or incomplete request coverage on YRCache ranks")
    if any(v != (input_len, input_len) for records in per_rank for v in records.values()):
        raise Failed("YRCache did not retrieve every input token on each TP rank")
    total, dram, disk, shared = map(sum, zip(*gets))
    if total != expected * tp:
        raise ValueError(f"incomplete or extraneous YRCache Get tier records ({total} rank tokens)")
    row["dram_tokens"], row["ssd_tokens"] = dram / tp, disk / tp
    goal = (expected * tp, 0) if tier == "dram" else (0, expected * tp)
    if ((dram, disk) != goal or shared or gpu or ext not in (expected, expected - n)):
        raise Failed(f"YRCache Get tiers and vLLM sources do not meet full {tier} coverage")

def verify_sources():
    vm = snapshots("vllm")
    if delta(vm, "vllm:request_success_total") != n:
        raise ValueError("vLLM request count differs from the isolated measurement workload")
    for source, field in (("external_kv_transfer", "external_tokens"), ("local_cache_hit", "gpu_hit_tokens"),
                          ("local_compute", "local_compute_tokens")):
        row[field] = delta(vm, "vllm:prompt_tokens_by_source_total", source=source)
    ext, gpu, compute = (row[key] for key in ("external_tokens", "gpu_hit_tokens", "local_compute_tokens"))
    if ext + gpu + compute != expected:
        raise ValueError("vLLM prompt counts differ from the isolated measurement workload")
    if backend == "lmcache":
        verify_lm(snapshots("backend"), ext, gpu, compute)
    elif backend == "yrcache":
        verify_yr(ext, gpu)
    else:
        raise ValueError(f"Unsupported backend for local disk hit verification: {backend}")

try:
    verify_sources()
    row[status_key] = "PASS"
except Failed as exc:
    row[status_key] = "FAIL"
    row.update(status="FAIL", reason=str(exc))
except (OSError, KeyError, TypeError, ValueError) as exc:
    row[status_key] = "UNVERIFIED"
    row.update(status="UNVERIFIED", reason=str(exc))
print(json.dumps(row))
sys.exit(0 if row[status_key] == "PASS" else 1)
PY
}

# 合并本后端实际执行的步骤结果，写入一行 result.csv。
write_backend_result() {
    VERIFY="$verify" MEASURE_SOURCE="${MEASURE_SOURCE:-}" "$PYTHON" - "$BACKEND_DIR" "$backend" "$REQUESTS" "$INPUT_TOKENS" "$OUTPUT_TOKENS" "$CONCURRENCY" \
        "$@" ${RESULT_PARTS[@]+"${RESULT_PARTS[@]}"} <<'PY'
import csv
import json
import os
import sys
from pathlib import Path

root = Path(sys.argv[1])
backend = sys.argv[2]
n, input_len, output_len, concurrency = map(int, sys.argv[3:7])
status, reason = sys.argv[7:9]
row = dict(backend=backend, status="", reason="", requests=n,
           input_tokens_per_request=input_len, output_tokens_per_request=output_len,
           concurrency=concurrency, avg_ttft_ms="", avg_tpot_ms="",
           output_throughput_tok_s="", total_throughput_tok_s="")
if os.environ["MEASURE_SOURCE"]:
    row.update(run_mode="measure-only", source_batch=os.environ["MEASURE_SOURCE"])
for fields in sys.argv[9:]:
    row.update(json.loads(fields))
if os.environ["VERIFY"] == "0":
    row["verification_status"] = "SKIPPED"
elif status == "PASS":
    row["verification_status"] = "PASS"
else:
    row["verification_status"] = row.get("status") or "UNVERIFIED"
row.update(status=status, reason=reason)
temp = root / "result.csv.tmp"
with temp.open("w", newline="") as out:
    writer = csv.DictWriter(out, fieldnames=row)
    writer.writeheader()
    writer.writerow(row)
temp.replace(root / "result.csv")
print(f"{backend}: {status}")
PY
}

# 默认保留缓存；指定清理时，先核对挂载点和本次创建的目录身份。
finish_cache_dir() {
    [[ -n $DISK_DIR ]] || return 0
    if [[ -n ${MEASURE_SOURCE:-} ]]; then
        printf '已保留来源 KV 缓存：%s\n' "$DISK_DIR"
        return 0
    fi
    if (( ! cleanup_cache )); then
        printf '已保留本次 KV 缓存：%s\n' "$DISK_DIR"
        return 0
    fi
    if (( STOP_FAILED )); then
        printf '服务停止异常，保留缓存：%s\n' "$DISK_DIR" >&2
        return 1
    fi
    if [[ -L $DISK_DIR || ! -d $DISK_DIR || ${DISK_DIR%/*} != "$DISK_ROOT" || -z $CREATED_CACHE_ID ]] ||
       ! mountpoint -q -- "$DISK_ROOT" || [[ $(stat -c '%d:%i' -- "$DISK_DIR") != "$CREATED_CACHE_ID" ]]; then
        printf '缓存目录或挂载点已变化，跳过删除：%s\n' "$DISK_DIR" >&2
        return 1
    fi
    # 连同同一文件系统上的 bind mount 一并检查，避免误删挂入目录里的其他数据。
    local mounts path
    mounts=$(findmnt -rno TARGET) || return 1
    while IFS= read -r path; do
        printf -v path '%b' "$path"
        if [[ $path == "$DISK_DIR" || $path == "$DISK_DIR/"* ]]; then
            printf '缓存目录含挂载点，跳过删除：%s\n' "$path" >&2
            return 1
        fi
    done <<< "$mounts"
    rm -rf --one-file-system --preserve-root=all -- "$DISK_DIR" || return 1
    printf '已清理本次 KV 缓存：%s\n' "$DISK_DIR"
}

# 切换步骤时关闭上一个计时区间，保留原始起止时间。
close_step() {
    [[ -n ${STEP_STARTED:-} ]] || return 0
    printf '%s\t%s\t%s\n' "$STEP" "$STEP_STARTED" "$1" >> "$BACKEND_DIR/timings.tsv"
}

begin_step() {
    local now=$EPOCHREALTIME
    close_step "$now"
    STEP=$1
    STEP_STARTED=$now
    printf '[%s] %s\n' "$(date '+%F %T')" "$STEP"
}

# YRCache 的 C++ 淘汰计数由 storage exporter 采集，独立于后端 HTTP 指标。
snapshot_yr_eviction() {
    [[ $1 == yrcache ]] || return 0
    local file="$BACKEND_DIR/fill/$2.eviction.prom"
    local url=${YR_STORAGE_METRICS_URL:-http://127.0.0.1:9009/metrics}
    if ! curl --noproxy '*' -fsS --max-time 8 --get --data-urlencode 'collect[]=storage_metrics' "$url" |
        awk '/^(yrcache_dram_evicted_chunks_total|yrcache_dram_write_bytes_total|yrcache_ssd_read_bytes_total|storage_metrics_collect_success)[ {]/' > "$file"; then
        : > "$file"
    fi
}

# 核对填充期间是否发生 DRAM 淘汰；持久化完成后、停服前调用。
check_fill_eviction() {
    local backend=$1
    snapshot_yr_eviction "$backend" after
    record_step_result "$backend" "$BACKEND_DIR/fill" "$REQUESTS" "$INPUT_TOKENS" \
        "$CHUNK_SIZE" "$KV_BYTES_PER_TOKEN" "$MODEL_NAME" "$TIER_URL" \
        "${YR_STORAGE_METRICS_URL:-http://127.0.0.1:9009/metrics}" <<'PY'
import json
import math
import re
import sys
import time
from pathlib import Path
from urllib.request import urlopen
from urllib.parse import urlencode

backend, phase, n, length, chunk, kv_bytes, model, tier_url, storage_url = sys.argv[1:]
storage_url += ("&" if "?" in storage_url else "?") + urlencode({"collect[]": "storage_metrics"})
phase = Path(phase)
n, length, chunk, kv_bytes = map(int, (n, length, chunk, kv_bytes))
row = {"fill_eviction_status": "UNVERIFIED"}

def samples(path, name):
    values = {}
    for line in (phase / path).read_text().splitlines():
        if not (line.startswith(name + " ") or line.startswith(name + "{")):
            continue
        match = re.fullmatch(r'[\w:]+(?:\{(.*)\})?\s+(\S+)(?:\s+\d+)?', line)
        if not match:
            raise ValueError(f"{path}: malformed {name}")
        labels = dict(re.findall(r'(\w+)="((?:\\.|[^"\\])*)"', match[1] or ""))
        if (labels.get("model_name", model) != model or labels.get("worker_id", "0") != "0"
                or labels.get("storage_worker_id", "0") != "0"):
            continue
        value = float(match[2])
        if not math.isfinite(value) or value < 0:
            raise ValueError(f"{path}: invalid {name}")
        key = tuple(sorted(labels.items()))
        if key in values:
            raise ValueError(f"{path}: duplicate {name} series")
        values[key] = value
    return values

before, after = "before.backend.prom", "persistence.prom"

def total(path, name):
    vals = samples(path, name)
    if not vals:
        raise ValueError(f"{path}: missing {name}")
    return sum(vals.values())

def increment(start, end, name):
    if not start or start.keys() != end.keys() or any(end[k] < v for k, v in start.items()):
        raise ValueError(f"{name}: missing, reset, or changed metric series")
    return sum(end[k] - v for k, v in start.items())

def check_yr_fill():
    counter = "yrcache_dram_evicted_chunks_total"
    if samples(before, counter) and samples(after, counter):
        row["fill_eviction_source"] = counter
        return increment(samples(before, counter), samples(after, counter), counter)
    first = "before.eviction.prom"
    native_writes = "yrcache_dram_write_bytes_total"
    store_tokens = "yrcache_client_store_tokens_total"
    retrieves = "yrcache_client_retrieve_tokens_total"
    lru = "yrcache_dram_lru_used_bytes"
    ssd = "yrcache_ssd_used_bytes"
    cap = "yrcache_dram_lru_capacity_bytes"
    process = "process_start_time_seconds"
    baseline = {name: total(before, name) for name in (lru, ssd, store_tokens, retrieves, process)}
    if baseline[lru] or baseline[ssd]:
        raise ValueError("fill started with a nonempty YRCache DRAM or SSD tier")
    current = "eviction-lru.backend.prom"
    native = "eviction-storage.prom"
    window = phase / "eviction-window.tsv"
    window.write_text("epoch\tstore_tokens\tretrieved_tokens\tlru_bytes\tssd_bytes\t"
                      "capacity_bytes\tnative_write_bytes\tnative_ssd_read_bytes\tevicted_chunks\n")
    deadline = time.monotonic() + 65
    stable = None
    while True:
        # 同次轮询刷新两个独立 exporter。Python gauge 默认每 10 秒更新。
        for url, path in ((tier_url, current), (storage_url, native)):
            with urlopen(url, timeout=5) as response:
                data = response.read().decode()
            if path == native:
                data = "\n".join(x for x in data.splitlines()
                                 if x.startswith(("yrcache_dram_write_bytes_total", counter,
                                                  "yrcache_ssd_read_bytes_total",
                                                  "storage_metrics_collect_success"))) + "\n"
            (phase / path).write_text(data)
        if total(current, process) != baseline[process]:
            raise ValueError("YRCache process changed during fill")
        old = samples(before, counter)
        new = samples(current, counter)
        if old and new:
            evicted = increment(old, new, counter)
        else:
            old, new = samples(first, counter), samples(native, counter)
            if old and not new:
                raise ValueError("YRCache native eviction counter disappeared")
            evicted = increment(old or dict.fromkeys(new, 0), new, counter) if new else None
        if evicted:
            row["fill_eviction_source"] = counter
            return evicted
        written = samples(native, native_writes)
        if len(written) != 1:
            raise ValueError("YRCache native DRAM write series missing or ambiguous")
        key = next(iter(written))
        socket = dict(key).get("socket_id")
        for path in (first, native):
            if not socket or samples(path, "storage_metrics_collect_success").get((("socket_id", socket),)) != 1:
                raise ValueError(f"{path}: worker socket {socket} is unavailable")
        native_delta = increment(samples(first, native_writes) or {key: 0}, written, native_writes)
        read = "yrcache_ssd_read_bytes_total"
        r0, r1 = samples(first, read), samples(native, read)
        if r0 and not r1:
            raise ValueError("YRCache SSD read counter disappeared")
        read_bytes = increment(r0 or dict.fromkeys(r1, 0), r1, read) if r1 else 0
        stored = total(current, store_tokens) - baseline[store_tokens]
        retrieved = total(current, retrieves) - baseline[retrieves]
        resident, disk_bytes, capacity = [total(current, k) for k in (lru, ssd, cap)]
        state = (stored, retrieved, resident, disk_bytes, capacity, native_delta, read_bytes, evicted)
        with window.open("a") as out:
            print(time.time(), *state, sep="\t", file=out)
        # 从空缓存填充，没有读回。全部提交量低于容量且仍逐字节保存在 DRAM/SSD。
        # C++ 的写流量作为活跃性证据，不用该指标推算 LRU 占用。
        admissible = (native_delta > 0 and read_bytes == retrieved == 0 and stored >= n * length
                      and stored * kv_bytes == resident == disk_bytes < capacity)
        now = time.monotonic()
        if admissible and state != stable:
            stable = state
            stable_since = now
        elif admissible and now - stable_since >= 20:
            row.update(fill_eviction_source="settled_store_tokens_and_resident_bytes",
                       fill_dram_native_written_bytes=int(native_delta), fill_stored_tokens=int(stored),
                       fill_dram_resident_bytes=int(resident), fill_dram_capacity_bytes=int(capacity))
            return 0
        elif not admissible:
            stable = None
        if now >= deadline:
            raise ValueError(f"YRCache fill did not settle with zero evictions; see {window.name}")
        time.sleep(2)

try:
    if total(before, "process_start_time_seconds") != total(after, "process_start_time_seconds"):
        raise ValueError("fill metrics came from different processes")
    if backend == "yrcache":
        evictions = check_yr_fill()
    elif backend == "lmcache":
        counter = "lmcache_mp_l1_evicted_chunks_total"
        first, last = samples(before, counter), samples(after, counter)
        if last:
            # OTel 在首个淘汰事件才创建计数，确认起始 L1 为空后以零为基线。
            if not first:
                if total(before, "lmcache_mp_l1_memory_usage_bytes") != 0:
                    raise ValueError("LMCache eviction baseline missing for nonempty L1")
                first = {key: 0 for key in last}
            evictions = increment(first, last, counter)
            row["fill_eviction_source"] = counter
        else:
            # 零事件时 OTel 没有该序列。按实际写入块数核对所有写入字节仍在 L1。
            written = "lmcache_mp_l1_write_chunks_total"
            chunks_written = total(after, written) - sum(samples(before, written).values())
            resident = total(after, "lmcache_mp_l1_memory_usage_bytes")
            ticks = "lmcache_mp_l1_eviction_loop_ticks_total"
            if (first or total(before, "lmcache_mp_l1_memory_usage_bytes") != 0
                    or total(after, ticks) <= total(before, ticks)
                    or chunks_written < n * ((length + chunk - 1) // chunk)
                    or resident != chunks_written * chunk * kv_bytes):
                raise ValueError("LMCache L1 writes and resident KV bytes do not establish zero evictions")
            row.update(fill_eviction_source="l1_write_chunks_and_resident_bytes",
                       fill_l1_written_chunks=int(chunks_written), fill_l1_resident_bytes=int(resident))
            evictions = 0
    else:
        raise ValueError(f"unsupported backend {backend}")
    row["fill_dram_evicted_chunks"] = evictions
    if evictions:
        row.update(fill_eviction_status="FAIL", status="FAIL",
                   reason=f"{backend}: {evictions:g} DRAM chunks evicted during fill")
    else:
        row["fill_eviction_status"] = "PASS"
except (OSError, ValueError) as exc:
    row.update(status="UNVERIFIED", reason=str(exc))
print(json.dumps(row))
sys.exit(0 if row["fill_eviction_status"] == "PASS" else 1)
PY
}


# 同一条失败信息写入后端流水日志和启动脚本的终端。
log_step_failure() {
    local line
    printf -v line '[%s] [%s] Case %s / %s / %s：%s' "$(date '+%F %T')" "$1" "$CASE_ID" "$backend" "$STEP" "$2"
    printf '%s\n' "$line" >&2
    printf '%s\n' "$line" >&3 || :
}

# 先报告当前步骤的结果，再停服务、处理缓存并写入 CSV。
backend_exit() {
    local rc=$? status=PASS reason= cleanup_reason=
    trap - EXIT INT TERM
    if (( ! verify )); then status=COMPLETED; fi
    if (( rc )); then
        status=${STEP_STATUS:-FAIL}
        local detail=${STEP_ERROR:-"退出码 ${rc}，详见 logs/run.log"}
        log_step_failure "$status" "$detail"
        reason="${STEP}：$detail"
    fi

    begin_step 退出清理
    if ! stop_services; then cleanup_reason="停止服务失败。"; fi
    if ! finish_cache_dir; then cleanup_reason+="本次缓存子目录未清理。"; fi
    if [[ -n $cleanup_reason ]]; then
        log_step_failure FAIL "$cleanup_reason"
        reason="${reason:+$reason }${STEP}：$cleanup_reason"
        status=FAIL
        if (( rc == 0 )); then rc=1; fi
    fi

    begin_step 写入后端结果
    if ! write_backend_result "$status" "$reason"; then
        log_step_failure FAIL "无法写入 $BACKEND_DIR/result.csv，详见 logs/run.log"
        if (( rc == 0 )); then rc=1; fi
    fi
    close_step "$EPOCHREALTIME"
    exit "$rc"
}

# 使用本机时间，保留已有时间戳。EvalScope 参数接在汇总下一行，共用该条时间戳。
timestamp_terminal_lines() {
    local line stamped='^\[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\]([[:space:]]|$)'
    while IFS= read -r line || [[ -n $line ]]; do
        if [[ $line =~ $stamped || $line == 'EvalScope 参数（'*'） '* ]]; then
            printf '%s\n' "$line"
        else
            printf '[%(%F %T)T] %s\n' -1 "$line"
        fi
    done
}

# 正式执行将终端输出暂存至批次创建；预览只打印到终端。
start_terminal_log() {
    local log_fd=
    local -a log_files=()
    BATCH_LOG_TMP=
    if (( ! dry )); then
        mkdir -p -- "$RESULT_PARENT"
        BATCH_LOG_TMP=$(mktemp -- "$RESULT_PARENT/.run-log.XXXXXXXX")
        exec {log_fd}>>"$BATCH_LOG_TMP"
        log_files=("/dev/fd/$log_fd")
    fi
    exec {BATCH_STDERR}>&2
    # 先生成时间戳再分流，两处内容一致。中断时继续接收后端的收尾消息。
    exec > >(trap '' INT TERM; timestamp_terminal_lines | tee -a -- "${log_files[@]}") 2>&1
    BATCH_LOGGER_PID=$!
    if [[ -n $log_fd ]]; then exec {log_fd}>&-; fi
    trap finish_terminal_log EXIT
}

# 关闭管道并等日志写完，再返回本批退出码。
finish_terminal_log() {
    local rc=$?
    trap - EXIT
    exec >&"$BATCH_STDERR" 2>&1
    exec {BATCH_STDERR}>&-
    if ! wait "$BATCH_LOGGER_PID"; then
        printf '[%(%F %T)T] 本批终端日志写入失败。\n' -1 >&2
        if (( rc == 0 )); then rc=1; fi
    fi
    if [[ -n ${BATCH_LOG_TMP:-} ]]; then rm -f -- "$BATCH_LOG_TMP"; fi
    exit "$rc"
}

# 按启动时间创建本批结果目录，重名时追加序号。
allocate_batch() {
    local suffix=0 prefix="$RESULT_PARENT/${BATCH_TIME}_perf_test-result"
    mkdir -p -- "$RESULT_PARENT"
    BATCH_DIR=$prefix
    until mkdir -- "$BATCH_DIR" 2>/dev/null; do
        [[ -e $BATCH_DIR ]] || die "无法创建结果目录：$BATCH_DIR"
        ((++suffix))
        BATCH_DIR="${prefix}_$suffix"
    done
}

# 将已有后端的 result.csv 合并到本批次的 summary.csv。
collect_results() {
    "$PYTHON" - "$BATCH_DIR" <<'PY'
import csv
import sys
from pathlib import Path

batch = Path(sys.argv[1])
parts = sorted(batch.glob("case*/*/result.csv"))
if parts:
    temp = batch / "summary.csv.tmp"
    rows = []
    for part in parts:
        with part.open(newline="") as src:
            result, = csv.DictReader(src)
        rows.append({"case": part.parent.parent.name, **result})
    columns = list(dict.fromkeys(key for row in rows for key in row))
    with temp.open("w", newline="") as out:
        writer = csv.DictWriter(out, fieldnames=columns)
        writer.writeheader()
        writer.writerows(rows)
    temp.replace(batch / "summary.csv")
PY
}

# 校验模板并打印配置、命令和执行顺序，供 dry-run 查看。
preview_ssd_replay() {
    local backend=$1 fill_profile=$2 measure_profile=$3
    DISK_DIR=${SOURCE_CACHE_DIR:-"$DISK_ROOT/<本次独立缓存目录>"}
    render_config "$backend" >/dev/null
    printf '\nCase %s / %s（GPU=[%s]，TP=%s）\n' "$CASE_ID" "$backend" "$CASE_GPU_IDS" "$TP"
    if [[ $backend == lmcache ]]; then
        printf 'L1 内存 %s GiB，fs_native 本地盘 %s workers。\n' "$DRAM_GIB" "$LM_WORKERS"
    else
        printf '每个 rank 有效内存 %s GiB（上限 %s，预留 %s），存储 worker %s。\n' \
            "$((YR_MAX_GIB - YR_RESERVE_GIB))" "$YR_MAX_GIB" "$YR_RESERVE_GIB" "$YR_WORKERS"
    fi
    printf '缓存盘 [%s] %s；正式轮目标为全部命中 SSD。\n' "$DISK_ID" "$DISK_ROOT"
    if [[ -n ${MEASURE_SOURCE:-} ]]; then
        printf '只跑测量轮，复用 SSD 缓存 %s\n' "$DISK_DIR"
        if (( verify )); then
            printf '步骤  启动测量实例 → 采集指标并重放 → 汇总性能 → 停服务 → 对照来源填充请求 → 检查本地盘全命中\n'
        else
            printf '步骤  启动测量实例 → 重放 → 汇总性能 → 停服务\n'
        fi
        preview_evalscope "$backend" measure "$measure_profile"
        return
    fi
    if (( cleanup_cache )); then
        printf '结束后清理本次 KV 缓存子目录。\n'
    else
        printf '结束后保留本次 KV 缓存子目录（默认）。\n'
    fi
    if (( verify )); then
        printf 'KV_BYTES_PER_TOKEN 将在服务就绪后按实际 KV 精度计算，写入该后端的 logs/run.log。\n'
        printf '步骤  启动 → 填充 → 核对填充请求并等待写盘 → 保盘重启 → 采集指标并重放 → 汇总性能 → 停服务 → 核对重放请求 → 检查本地盘全命中\n'
    else
        printf '步骤  启动 → 填充 → 复用缓存目录重启 → 重放 → 汇总性能 → 停服务\n'
    fi
    preview_evalscope "$backend" fill "$fill_profile"
    preview_evalscope "$backend" measure "$measure_profile"
}


# ---------- 批次执行入口 ----------
# 对选中的后端串行执行同一套 Case 步骤；正式运行时为每个后端单独保存结果。
run_backends() {
    local steps=$1 backend step_rc BACKEND_DIR DISK_ID DISK_ROOT CONFIG_NAME TIER_URL DISK_DIR=
    local SOURCE_CACHE_DIR= SOURCE_CACHE_ID= SOURCE_KV_BYTES= SOURCE_KV_DTYPE= SOURCE_FILL_DIR=
    local -a backends=(lmcache yrcache)
    if [[ -n $filter_backend ]]; then backends=("$filter_backend"); fi

    for backend in "${backends[@]}"; do
        if [[ $run_mode != run ]]; then
            "$steps" "$backend" "$run_mode"
            continue
        fi
        BACKEND_DIR="$BATCH_DIR/case$CASE_ID/$backend"
        mkdir -p "$BACKEND_DIR"/{config,logs}
        printf 'Case %s / %s 开始，流水日志 %s/logs/run.log\n' "$CASE_ID" "$backend" "$BACKEND_DIR"
        (
            STEP=准备 STEP_STATUS= STEP_ERROR=
            STEP_STARTED=$EPOCHREALTIME
            printf 'step\tstart_epoch\tend_epoch\n' > "$BACKEND_DIR/timings.tsv"
            RESULT_PARTS=()
            EVALSCOPE_STARTED=
            DISK_DIR= CREATED_CACHE_ID= STOP_FAILED=0
            trap backend_exit EXIT
            trap 'exit 143' TERM
            "$steps" "$backend" run
        ) 3>&2 > "$BACKEND_DIR/logs/run.log" 2>&1 &
        child=$!
        step_rc=0
        wait "$child" || step_rc=$?
        child=
        if (( step_rc )); then errors=1; fi
        collect_results
        printf 'Case %s / %s 结束（退出码 %s）\n' "$CASE_ID" "$backend" "$step_rc"
    done
}

# 这些 Case 会在重启后从 SSD 重放；同实例 DRAM 用例需重新填充。
supports_ssd_replay() {
    case $1 in
        1|2|3|4|7|10) return 0 ;;
        *) return 1 ;;
    esac
}

# 解析选项，按编号调用各 Case 的入口。
main() {
    local filter_case= filter_backend= dry=0 cleanup_cache=0 verify=0 errors=0 child=
    local run_mode=validate case_id seen=, MEASURE_SOURCE= batch_mode=full
    local -a selected_cases=("${CASES_TO_RUN[@]}")
    while (( $# )); do
        case $1 in
            -h|--help) usage | timestamp_terminal_lines; return ;;
            --verify) verify=1; shift ;;
            --dry-run) dry=1; shift ;;
            --cleanup-cache) cleanup_cache=1; shift ;;
            --case|--backend|--measure-only-from)
                (( $# >= 2 )) && [[ -n $2 && $2 != --* ]] || die "$1 缺少参数"
                case $1 in
                    --case) filter_case=$2 ;;
                    --backend) filter_backend=$2 ;;
                    --measure-only-from) MEASURE_SOURCE=$2 ;;
                esac
                shift 2 ;;
            *) die "未知选项 $1，请使用 --help 查看用法" ;;
        esac
    done
    case $filter_backend in
        lmcache|yrcache|'') ;;
        *) die "未知后端：$filter_backend" ;;
    esac
    if [[ -n $MEASURE_SOURCE ]]; then
        (( ! cleanup_cache )) || die "--measure-only-from 和 --cleanup-cache 不能同时使用：来源缓存必须保留"
        [[ -d $MEASURE_SOURCE ]] || die "找不到来源批次目录：$MEASURE_SOURCE"
        MEASURE_SOURCE=$(cd -- "$MEASURE_SOURCE" && pwd -P)
        batch_mode=measure-only
    fi
    if [[ -n $filter_case ]]; then
        [[ $filter_case =~ ^[1-9][0-9]*(,[1-9][0-9]*)*$ ]] || die "--case 格式错误，请使用 1 或 1,2 这样的编号列表"
        IFS=, read -r -a selected_cases <<< "$filter_case"
    elif [[ -n $MEASURE_SOURCE ]]; then
        selected_cases=()
        for case_id in "${CASES_TO_RUN[@]}"; do
            if supports_ssd_replay "$case_id" && [[ -d "$MEASURE_SOURCE/case$case_id" ]]; then
                selected_cases+=("$case_id")
            fi
        done
        (( ${#selected_cases[@]} )) || die "来源批次 $MEASURE_SOURCE 中没有与默认执行列表匹配的 SSD 重放用例"
    fi
    (( ${#selected_cases[@]} )) || die "没有可执行的 Case，请检查 --case 和 CASES_TO_RUN"
    for case_id in "${selected_cases[@]}"; do
        [[ $case_id =~ ^[1-9][0-9]*$ ]] && declare -F "run_case_$case_id" >/dev/null ||
            die "当前未接入 Case $case_id"
        [[ $seen != *",$case_id,"* ]] || die "Case $case_id 在执行列表中重复"
        seen+="$case_id,"
        if [[ -n $MEASURE_SOURCE ]] && ! supports_ssd_replay "$case_id"; then
            die "Case $case_id 不支持跨批次 SSD 复测（支持 1、2、3、4、7、10）"
        fi
    done

    start_terminal_log
    [[ -x $VENV/bin/python3 && -r $VENV/bin/activate ]] || die "找不到 venv：$VENV"
    unset PYTHONPATH PYTHONHOME LMCACHE_ROOT
    export PYTHONNOUSERSITE=1
    # shellcheck disable=SC1091
    source "$VENV/bin/activate"
    PYTHON="$VENV/bin/python3"
    [[ -d $MODEL_DIR && -r $VENV/bin/evalscope ]] || die "请核对 MODEL_DIR 和 EvalScope 环境"
    if (( ! dry )); then
        exec 9<"$SCRIPT_DIR"
        flock -n 9 || die '此目录下已有一批测试在运行'
    fi
    # 先校验本次选中的所有来源，再创建结果目录或启动任何后端。
    for case_id in "${selected_cases[@]}"; do
        "run_case_$case_id" "$case_id"
    done
    if (( ! dry )); then
        allocate_batch
        mv -- "$BATCH_LOG_TMP" "$BATCH_DIR/run.log"
        BATCH_LOG_TMP=
        printf 'run_mode=%s\ncleanup_cache=%s\nverify=%s\n' "$batch_mode" "$cleanup_cache" "$verify" > "$BATCH_DIR/run-options.txt"
        if [[ -n $MEASURE_SOURCE ]]; then
            printf 'source_batch=%s\n' "$MEASURE_SOURCE" >> "$BATCH_DIR/run-options.txt"
            printf '只执行测量轮，来源批次 %s\n' "$MEASURE_SOURCE"
        fi
        printf '本批结果目录 %s\n' "$BATCH_DIR"
        trap 'if [[ -n $child ]]; then kill -TERM "$child" 2>/dev/null || true; wait "$child" || true; fi; collect_results; exit 130' INT TERM
    fi
    if (( verify )); then
        printf '已启用 --verify，将采集指标并执行各 Case 的验收。\n'
    else
        printf '仅压测并记录性能，跳过指标采集与验收（SKIPPED）。\n'
    fi
    run_mode=run
    if (( dry )); then run_mode=preview; fi
    local case_started
    for case_id in "${selected_cases[@]}"; do
        case_started=$EPOCHREALTIME
        "run_case_$case_id" "$case_id"
        if [[ $run_mode == run ]]; then
            printf 'case\tstart_epoch\tend_epoch\n%s\t%s\t%s\n' "$case_id" "$case_started" "$EPOCHREALTIME" > "$BATCH_DIR/case$case_id/timing.tsv"
        fi
    done
    if (( ! dry )); then
        trap - INT TERM
        printf '批次汇总 %s/summary.csv\n' "$BATCH_DIR"
    fi
    return "$errors"
}

main "$@"
