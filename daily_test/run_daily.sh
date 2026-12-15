#!/usr/bin/env bash
set +x
set -euo pipefail

if (( $# != 0 )); then
    printf '用法  bash %s\n' "${BASH_SOURCE[0]}" >&2
    exit 2
fi
script_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
umask 077
export DAILY_HOME=${DAILY_HOME:-/workspaces/85-perf_daily}
config_file=${DAILY_ENV_FILE:-"$DAILY_HOME/data/daily.env"}
if [[ -f $config_file || -n ${DAILY_ENV_FILE:-} ]]; then
    set -a
    source "$config_file"
    set +a
fi
export VENV_DIR=${VENV_DIR:-"$DAILY_HOME/.venv_perf_daily"}
export PERF_DATA_DIR=${PERF_DATA_DIR:-"$DAILY_HOME/data"}
export PERF_RUNS_DIR=${PERF_RUNS_DIR:-"$DAILY_HOME/runs"}
feishu_env_file=${FEISHU_ENV_FILE:-"$DAILY_HOME/data/feishu-test.env"}

runs_dir=$PERF_RUNS_DIR
mkdir -p -- "$runs_dir"
run_dir=$(mktemp -d "$runs_dir/run.XXXXXXXX")

perf_status=0
bash "$script_dir/run_perf.sh" --run-dir "$run_dir" || perf_status=$?
unset BUILD_PASSWORD JENKINS_USER JENKINS_API_TOKEN JENKINS_PASSWORD

report_status=0
(
    if [[ -z ${FEISHU_WEBHOOK:-} ]]; then
        source "$feishu_env_file" || exit 1
    fi
    export FEISHU_WEBHOOK="${FEISHU_WEBHOOK:?请配置飞书机器人 Webhook}"
    exec python3 "$script_dir/report_ttft.py" daily "$PERF_DATA_DIR" "" --run-id "${run_dir##*/}"
) || report_status=$?

printf '压测退出码 %d，日报退出码 %d\n' "$perf_status" "$report_status"
if (( report_status != 0 )); then
    exit "$report_status"
fi
exit "$perf_status"
