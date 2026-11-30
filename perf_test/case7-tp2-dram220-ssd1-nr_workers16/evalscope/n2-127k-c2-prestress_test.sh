#!/bin/bash
set -o pipefail

url=http://192.168.255.85:8000/v1/chat/completions
model=deepseek-14b
tokenizer_path=/workspaces/modelscope-yrcache/modelscope/deepseek-ai/DeepSeek-R1-Distill-Qwen-14B
OUTPUT_TOKENS=1
DEFAULT_SCENE=127k

# 场景配置：输入长度、默认请求数、seed、默认并发
declare -A SCENES=(
    [4k]="4096:64:40:64"
    [8k]="8192:32:41:32"
    [16k]="16384:16:42:16"
    [32k]="32768:8:43:8"
    [64k]="65536:4:44:4"
    [127k]="130048:2:45:2"
)

die() { printf '错误：%s\n' "$*" >&2; exit 1; }

positive_integer() {
    local value=$1 option=$2
    [[ "$value" =~ ^0*([1-9][0-9]*)$ ]] || die "$option 需要正整数"
    value=${BASH_REMATCH[1]}
    [[ "$(( value ))" == "$value" ]] || die "$option 超出整数范围"
    printf '%s\n' "$value"
}

scene=""
batch_override=""
number_override=""
while (($#)); do
    if [[ "$1" == --help || "$1" == -h ]]; then
        cat <<'EOF'
用法：kv_prestress_single.sh [选项]

每次运行一个场景，未指定 --scene 时使用脚本顶部的 DEFAULT_SCENE。
  --scene NAME           覆盖默认场景，可选 4k/8k/16k/32k/64k/127k
  --batch N              覆盖并发数，最多为请求总数
  --number N             覆盖请求总数
  --url URL              覆盖本次请求的接口地址
  --model NAME           覆盖模型名
  --tokenizer-path PATH  覆盖 tokenizer 路径

输出长度由脚本顶部的 OUTPUT_TOKENS 配置。
例：--scene 32k
    --scene 32k --batch 4 --number 16
EOF
        printf '当前默认场景：%s\n' "$DEFAULT_SCENE"
        exit 0
    fi
    [[ -n "${2:-}" && "$2" != -* ]] || die "$1 需要参数值"
    case "$1" in
        --scene)
            [[ -z "$scene" ]] || die "每次只能指定一个场景"
            scene=${2,,} ;;
        --batch) batch_override=$(positive_integer "$2" "$1") || exit 1 ;;
        --number) number_override=$(positive_integer "$2" "$1") || exit 1 ;;
        --url) url=$2 ;;
        --model) model=$2 ;;
        --tokenizer-path) tokenizer_path=$2 ;;
        *) die "未知选项 $1" ;;
    esac
    shift 2
done

scene=${scene:-${DEFAULT_SCENE,,}}
[[ "$scene" =~ ^[0-9]+k$ ]] || die "无效场景 $scene"
config=${SCENES[$scene]:-}
[[ -n "$config" ]] || die "未知场景 $scene"
IFS=: read -r prompt default_number seed default_parallel <<< "$config"

number=${number_override:-$default_number}
parallel=${batch_override:-$default_parallel}
if (( parallel > number )); then
    [[ -z "$batch_override" ]] || die "--batch 不能大于请求总数 $number，请同时调大 --number"
    parallel=$number
fi
OUTPUT_TOKENS=$(positive_integer "$OUTPUT_TOKENS" OUTPUT_TOKENS) || exit 1
tag="test_${scene}_b${parallel}"

command -v evalscope >/dev/null 2>&1 || die "未找到 evalscope 命令"
mkdir -p "$PWD/results" || die "无法创建结果目录"
result_dir=$(mktemp -d "$PWD/results/kv_cache_${tag}_$(date '+%Y%m%d_%H%M%S')_XXXXXX") || die "无法创建本次结果目录"
report_dir="$result_dir/evalscope"
run_log="$result_dir/logs/$tag.log"
csv_file="$PWD/kv_cache_result.csv"
mkdir -p "$result_dir/logs" "$report_dir" || die "无法创建日志和报告目录"
exec > >(tee -a "$result_dir/summary.txt") 2>&1

command_args=(evalscope perf
    --url "$url" --model "$model" --tokenizer-path "$tokenizer_path"
    --api openai --dataset random --outputs-dir "$report_dir"
    --parallel "$parallel" --number "$number" --seed "$seed"
    --min-prompt-length "$prompt" --max-prompt-length "$prompt"
    --min-tokens "$OUTPUT_TOKENS" --max-tokens "$OUTPUT_TOKENS"
)
{
    printf 'scene=%s seed=%s\n' "$scene" "$seed"
    printf 'prompt_length=%s number=%s parallel=%s output_tokens=%s\n' "$prompt" "$number" "$parallel" "$OUTPUT_TOKENS"
    printf '%q ' "${command_args[@]}"
    printf '\n'
} | tee "$result_dir/run_params.txt" || die "无法记录运行参数"

"${command_args[@]}" > "$run_log" 2>&1
rc=$?
status=PASS
if (( rc != 0 )); then
    status=FAIL
    rerun_file="$result_dir/rerun_$tag.sh"
    {
        printf '#!/bin/bash\nexec '
        printf '%q ' "${command_args[@]}"
        printf '\n'
    } > "$rerun_file" && chmod +x "$rerun_file"
fi

metrics=',,,'
benchmark_log=$(find "$report_dir" -type f -name benchmark.log -print -quit)
if [[ -n "$benchmark_log" ]]; then
    metrics=$(awk -F '│' '
        NF >= 3 { gsub(/^ +| +$/, "", $2); gsub(/[[:space:],]/, "", $3); val[$2] = $3 }
        END { printf "%s,%s,%s,%s", val["Avg TTFT (ms)"], val["Avg TPOT (ms)"],
               val["Output Throughput (tok/s)"], val["Total Throughput (tok/s)"] }
    ' "$benchmark_log") || metrics=',,,'
fi

{
    if command -v flock >/dev/null 2>&1; then
        flock -x 9 || die "无法锁定 $csv_file"
    fi
    if [[ ! -s "$csv_file" ]]; then
        printf '%s\n' 'timestamp,model,phase,scene,case,seed,prompt_length,number,parallel,url,TTFT(ms),TPOT(ms),Output Throughput(tok/s),Total Throughput(tok/s),status' >&9 || die "无法写入 CSV 表头"
    fi
    # 兼容已有 CSV 表头，原 case 列留空。
    printf '%s,"%s",test,%s,,%s,%s,%s,%s,"%s",%s,%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" \
        "${model//\"/\"\"}" "$scene" "$seed" "$prompt" "$number" "$parallel" \
        "${url//\"/\"\"}" "$metrics" "$status" >&9
} 9>>"$csv_file" || die "无法写入 $csv_file"

printf '%s %s (exit=%s)\nTTFT/TPOT/输出吞吐/总吞吐：%s\n日志：%s\n报告：%s\nCSV：%s\n' \
    "$tag" "$status" "$rc" "$metrics" "$run_log" "$report_dir" "$csv_file"
exit "$rc"
