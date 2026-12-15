#!/usr/bin/env bash
set +x
set -euo pipefail

script_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}

if [[ $# == 1 && ( $1 == --help || $1 == -h ) ]]; then
    cat <<'HELP'
在 Linux 压测机上运行 VENV_DIR=/path/to/venv bash run_perf.sh
安装 Jenkins wheel 后调用一次集成 run.sh，运行其中选中的 YRCache 用例。
bash run_perf.sh --daily-report [YYYY-MM-DD] 从历史预览或发送指定日期的日报。
PERF_DATA_DIR 指定历史目录，人工基线位于套件的 baseline/baseline.csv，PERF_RUNS_DIR 指定批次归档目录。
HELP
    exit 0
fi

umask 077
daily_home=${DAILY_HOME:-/workspaces/85-perf_daily}
data_dir=${PERF_DATA_DIR:-"$daily_home/data"}
run_dir=
case ${1:-} in
    --daily-report)
        (( $# <= 2 )) || fail '日报最多接受一个 YYYY-MM-DD 日期'
        exec python3 "$script_dir/report_ttft.py" daily "$data_dir" "${2:-}"
        ;;
    --run-dir)
        (( $# == 2 )) && [[ -d $2 && -z $(ls -A -- "$2") ]] || fail '需要本次新建的空批次目录'
        run_dir=$2
        ;;
    *) (( $# == 0 )) || fail '请运行 bash run_perf.sh --help 查看用法' ;;
esac

[[ -n ${VENV_DIR:-} && -d $VENV_DIR ]] || fail '请设置 VENV_DIR 为已有虚拟环境的目录'
VENV_DIR=$(CDPATH='' cd -- "$VENV_DIR" && pwd -P)
VENV_PYTHON="$VENV_DIR/bin/python3"
[[ -f $VENV_DIR/pyvenv.cfg && -x $VENV_PYTHON ]] || fail "找不到虚拟环境的 Python 环境 $VENV_DIR"
command -v flock >/dev/null || fail '缺少 flock 命令'

unset FEISHU_WEBHOOK
exec 9>> "$VENV_DIR/.perf-test.lock"
flock -n 9 || fail "已有压测流程正在使用虚拟环境 $VENV_DIR"

mkdir -p -- "$data_dir"
runs_dir=${PERF_RUNS_DIR:-"$daily_home/runs"}
if [[ -z $run_dir ]]; then
    mkdir -p -- "$runs_dir"
    run_dir=$(mktemp -d "$runs_dir/run.XXXXXXXX")
fi
run_dir=$(cd -- "$run_dir" && pwd -P)
missing_case_status=build_failed
build_metadata=

record_history() {
    local status=$?
    trap - EXIT
    trap '' INT TERM
    if flock -x "$data_dir/.yrcache-history.lock" "$VENV_PYTHON" "$script_dir/report_ttft.py" \
        record "$data_dir" "$run_dir" "$missing_case_status" "$build_metadata" --runner-exit-code "$status" 9>&-; then
        exit "$status"
    fi
    (( status != 0 )) || status=1
    exit "$status"
}
trap record_history EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '本次运行目录 %s\n' "$run_dir"

printf '构建并下载 wheel\n'
if ! WHEEL_OUTPUT_DIR="$run_dir/wheels" bash "$script_dir/build_vllm_wheel.sh" \
    9>&- > "$run_dir/wheel.path" 2> >(tee "$run_dir/jenkins.log" >&2); then
    fail "Jenkins 构建或下载失败，见 $run_dir/jenkins.log"
fi
unset BUILD_PASSWORD JENKINS_API_TOKEN JENKINS_PASSWORD
wheel_path=$(< "$run_dir/wheel.path")
[[ $wheel_path == "$run_dir/wheels/"*.whl && -f $wheel_path && -s $wheel_path ]] ||
    fail "Jenkins 脚本返回的 wheel 路径无效，见 $run_dir/wheel.path"
build_metadata="${wheel_path%.whl}.build.json"

missing_case_status=install_failed
printf '安装本次构建的 wheel\n'
if ! "$VENV_PYTHON" -m pip install --force-reinstall --no-deps "$wheel_path" \
    9>&- > "$run_dir/install.log" 2>&1; then
    fail "wheel 安装失败，见 $run_dir/install.log"
fi

missing_case_status=failed
runner="$script_dir/perf_test/run.sh"
model_dir=${MODEL_DIR:-$daily_home/models/DeepSeek-R1-Distill-Qwen-14B}
runner_pid=
stop_runner() {
    trap '' TERM INT
    if [[ -n $runner_pid ]]; then
        kill -TERM "$runner_pid" 2>/dev/null || true
        wait "$runner_pid" || true
    fi
    exit "$1"
}
trap 'stop_runner 130' INT
trap 'stop_runner 143' TERM
printf '执行集成测试，流水日志 %s/runner.log\n' "$run_dir"
VENV="$VENV_DIR" MODEL_DIR="$model_dir" RESULT_PARENT="$run_dir" \
    bash "$runner" --case 4,5,6,7,8,9,10 --backend yrcache --cleanup-cache 9>&- > >(tee "$run_dir/runner.log") 2>&1 &
runner_pid=$!
wait "$runner_pid"
