# YRCache 性能日报

`run_daily.sh` 从 Jenkins 构建并下载 YRCache wheel，安装到指定虚拟环境，调用一次 `perf_test/run.sh` 执行 Case 4、5、6、7、8、9、10。脚本从本批 `summary.csv` 记录平均 TTFT，再将人工基线、昨日和本批结果发到飞书。当前只压测 YRCache，使用默认性能模式，跳过命中验收。

## 已部署的 85

**85 已配置每天北京时间 02:00 执行。** 需要额外手动跑一批时，确认 GPU 空闲后执行下列命令。它会更新 YRCache 并向已配置的群发送日报。

```bash
bash /workspaces/85-perf_daily/daily_test/run_daily.sh
```

## 新机器首次部署

以下命令在新机器的 Linux Bash 终端执行。示例假设运行账号对 `/workspaces` 有写权限。请把代码和持久化数据分开存放。

| 目录 | 用途 |
| --- | --- |
| `/workspaces/work_scripts/daily_test/` | 新机器克隆的套件，包含脚本、模板和人工基线 |
| `/workspaces/85-perf_daily/` | 默认运行根目录 `DAILY_HOME`，保存本机配置、历史、批次数据和虚拟环境。目录名中的 85 不会让脚本连接到其他机器 |

### 1. 克隆仓库

在新机器上克隆仓库并进入套件目录。若已拉取最新的主分支，直接进入仓库下的 `daily_test/` 目录即可。

```bash
cd /workspaces
git clone --depth 1 https://github.com/liupan1111/work_scripts.git
cd work_scripts/daily_test
ls -l run_daily.sh config/daily.env.example baseline/baseline.csv
```

### 2. 准备基础环境

请用团队验证过的镜像或环境制品准备独立虚拟环境。仓库不包含虚拟环境、模型权重或真实凭据。每次运行时，套件只通过 `pip install --force-reinstall --no-deps` 安装本批 YRCache wheel，其他依赖需提前装好。

| 检查项 | 85 的参考配置和部署注意事项 |
| --- | --- |
| GPU 和驱动 | 两张 NVIDIA L20，驱动 610.43.02。Case 7、9 使用 GPU 0 和 1，其余用例使用 GPU 0 |
| 运行环境 | Linux x86_64、Bash 5、系统 Python 3。虚拟环境使用 Python 3.12.3、PyTorch 2.13.0、vLLM 0.30.0、EvalScope 1.14.0，并安装了 LMCache 0.5.3。只有单独运行单卡 LMCache 服务时才需要 numactl |
| 构建兼容性 | [构建脚本](build_vllm_wheel.sh) 指定 `vllm_version=0.30.0`、`compute_version=89`，默认 wheel 为 `cp312`。更换 GPU 架构、Python 或 vLLM 版本前请核对构建参数和 wheel 兼容性 |
| 模型 | 默认使用 DeepSeek-R1-Distill-Qwen-14B，本地目录应有权重、配置和 tokenizer |
| 内存和缓存盘 | 部分单卡用例的 YRCache 内存上限为 232 GiB，需为系统和服务留出空间。准备有足够可用容量的 SSD 挂载点 |
| 外部服务 | 测试机需要能访问 Jenkins 的 `yrcache-venv` 任务、wheel 下载服务和飞书机器人 |

先检查 GPU、内存、磁盘和命令行工具。补齐缺少的依赖后再继续。

```bash
nvidia-smi -L
free -h
df -h
for cmd in git bash python3 curl jq unzip flock mountpoint setsid findmnt ss sha256sum; do
  command -v "$cmd" || echo "缺少 $cmd"
done
```

### 3. 创建本机配置

在同一终端中设置 `DAILY_HOME`。如需更换位置，请选用仓库外的持久化目录。下面的命令只创建缺失的配置文件，保留已有内容。

```bash
cd /workspaces/work_scripts/daily_test
export DAILY_HOME=/workspaces/85-perf_daily
umask 077
install -d -m 700 "$DAILY_HOME/data"
test -e "$DAILY_HOME/data/daily.env" || install -m 600 config/daily.env.example "$DAILY_HOME/data/daily.env"
test -e "$DAILY_HOME/data/feishu-test.env" || install -m 600 /dev/null "$DAILY_HOME/data/feishu-test.env"
vi "$DAILY_HOME/data/daily.env"
```

按本机实际情况编辑从 [配置示例](config/daily.env.example) 复制的文件。Bash 会加载该文件，含空格或特殊字符的值请妥善引用。两个配置文件的权限应为 `600`。密码、令牌和 Webhook 只保存在运行机器上。

| 配置项 | 填写内容 |
| --- | --- |
| `VENV_DIR` | 虚拟环境目录，应包含 `pyvenv.cfg`、`bin/activate`、`bin/python3`、`bin/vllm`、`bin/evalscope` |
| `MODEL_DIR`、`MODEL_NAME` | 模型目录和可选的服务名。更换模型后请重新评估人工基线是否适用 |
| `DISK_1` | 当前 YRCache 使用的 SSD 挂载点。请用 `mountpoint` 确认，缓存子目录由脚本分配 |
| `API_PORT` | 默认 8000。还需确保 5555、5556、5557、8500、8702 端口可用 |
| `JENKINS_URL`、`WHEEL_DOWNLOAD_URL`、`COMPILER_HOST` | Jenkins 根地址、制品下载基址、编译机地址 |
| `BUILD_PASSWORD` | 编译机密码，定时执行时须预先提供。若 Jenkins 需要认证，另填 `JENKINS_USER` 和 `JENKINS_API_TOKEN` |
| `AUTOTEST_YRCACHE_REF` | 要构建的 YRCache 分支，默认 `release-1.9.x` |
| `PERF_DATA_DIR`、`PERF_RUNS_DIR` | 历史目录和批次归档目录，默认分别为 `$DAILY_HOME/data` 和 `$DAILY_HOME/runs` |
| `FEISHU_ENV_FILE` | 飞书配置文件，默认 `$DAILY_HOME/data/feishu-test.env` |

编辑飞书配置。如果修改了 `FEISHU_ENV_FILE`，请使用对应的文件路径。

```bash
vi "$DAILY_HOME/data/feishu-test.env"
```

将以下一行写入该文件，并换成实际的机器人地址。

```bash
FEISHU_WEBHOOK='替换为实际的飞书机器人 Webhook'
```

入口默认加载 `$DAILY_HOME/data/daily.env`，也可在启动前导出 `DAILY_ENV_FILE` 指向其他配置文件。若环境中已设置 `FEISHU_WEBHOOK`，入口会优先使用它。

**需要延续已有日报时**，首次执行前将原 `yrcache_history.csv` 安全复制到 `PERF_DATA_DIR`。目标已有历史时，请先核对再合并。全新部署会从首批开始积累历史，人工基线随仓库提供。

### 4. 离线预检

在套件目录执行下列命令。预检读取本机配置，检查依赖和挂载点，预览 7 个 Case 的运行命令。它不会触发 Jenkins、启动压测或发送飞书。只有底层 `perf_test/run.sh` 接受 `--dry-run`，日报入口 `run_daily.sh` 不接受参数。

```bash
(
  set +x
  set -euo pipefail
  export DAILY_HOME=${DAILY_HOME:-/workspaces/85-perf_daily}
  source "${DAILY_ENV_FILE:-$DAILY_HOME/data/daily.env}"
  if [[ -z ${FEISHU_WEBHOOK:-} ]]; then
    source "${FEISHU_ENV_FILE:-$DAILY_HOME/data/feishu-test.env}"
  fi
  : "${JENKINS_URL:?缺少 Jenkins 地址}" "${WHEEL_DOWNLOAD_URL:?缺少下载地址}"
  : "${COMPILER_HOST:?缺少编译机地址}" "${BUILD_PASSWORD:?缺少编译机密码}"
  : "${FEISHU_WEBHOOK:?缺少飞书 Webhook}"
  unset BUILD_PASSWORD JENKINS_USER JENKINS_API_TOKEN JENKINS_PASSWORD FEISHU_WEBHOOK

  for file in pyvenv.cfg bin/activate bin/python3 bin/vllm bin/evalscope; do
    [[ -r "$VENV_DIR/$file" ]] || { echo "无法读取 $VENV_DIR/$file"; exit 1; }
  done
  [[ -r "$MODEL_DIR/config.json" ]] || { echo "请检查 MODEL_DIR"; exit 1; }
  mountpoint "$DISK_1"
  df -h "$DISK_1"
  for pkg in torch vllm evalscope; do
    "$VENV_DIR/bin/python3" -m pip show "$pkg" | grep -E '^(Name|Version):'
  done
  VENV="$VENV_DIR" MODEL_DIR="$MODEL_DIR" MODEL_NAME="${MODEL_NAME:-deepseek-14b}" \
    DISK_1="$DISK_1" API_PORT="${API_PORT:-8000}" RESULT_PARENT="${PERF_RUNS_DIR:-$DAILY_HOME/runs}" \
    bash perf_test/run.sh --case 4,5,6,7,8,9,10 --backend yrcache --cleanup-cache --dry-run
)
```

检查预览中的模型、SSD 和 GPU 参数。Jenkins 鉴权、安装、模型加载和飞书回执仍需在正式运行时确认。

### 5. 正式运行并核对结果

确认 GPU 空闲且飞书机器人目标正确后，在同一终端中运行。此命令会安装 YRCache、占用 GPU、写入历史并发送日报。

```bash
bash /workspaces/work_scripts/daily_test/run_daily.sh
```

正常完成时终端显示“压测退出码 0，日报退出码 0”。按终端打印的本次运行目录核对以下文件。

| 文件 | 核对内容 |
| --- | --- |
| `jenkins.log`、`wheel.path`、`install.log` | 构建、下载的 wheel 路径和安装结果 |
| `runner.log`、`<时间戳>_perf_test-result/summary.csv` | 7 个 Case 的状态、请求成功数和失败数、平均 TTFT |
| `$PERF_DATA_DIR/yrcache_history.csv` | 本批历史记录。首批缺少昨日数据时，日报昨日列显示“无结果” |

需要查看当天日报时，在套件目录执行以下命令。它只输出终端预览，不重复测试或发消息。可将日期表达式替换为 `YYYY-MM-DD` 格式的实际日期。

```bash
env -u FEISHU_WEBHOOK bash ./run_perf.sh --daily-report "$(TZ=Asia/Shanghai date +%F)"
```

单独执行 `run_perf.sh` 不会加载 `daily.env`。若历史目录不在 `$DAILY_HOME/data`，请在预览前显式导出 `PERF_DATA_DIR`。

### 6. 可选设置每日 02:00 定时任务

手动执行成功后，检查新机器的 cron 服务和时区。下面的示例按服务器本地时间执行，服务器使用北京时间时对应北京时间 02:00。若 85 仍在向同一群发送日报，请先确认是否需要两台机器都发送。

使用有权访问 GPU、模型和配置的运行账号执行 `crontab -e`，确认没有重复任务后添加以下一行。示例使用**新机器的 Git 克隆路径**。若修改过运行根目录或配置路径，请在定时命令中显式设置 `DAILY_HOME` 或 `DAILY_ENV_FILE`，并相应调整日志路径。

```cron
0 2 * * * /bin/bash -c 'umask 077; mkdir -p /workspaces/85-perf_daily/cron && /bin/bash /workspaces/work_scripts/daily_test/run_daily.sh >> /workspaces/85-perf_daily/cron/$(date +\%F).log 2>&1'
```

用 `crontab -l` 核查，保留日期格式中百分号前的反斜杠。定时日志按日期追加到 `/workspaces/85-perf_daily/cron/YYYY-MM-DD.log`。

## 套件文件和运行数据

| 路径 | 用途 |
| --- | --- |
| [run_daily.sh](run_daily.sh) | 日报总入口 |
| [run_perf.sh](run_perf.sh) | 安装 wheel，调用一次集成测试，将本批结果交给历史记录程序 |
| [build_vllm_wheel.sh](build_vllm_wheel.sh) | Jenkins 构建及下载 |
| [report_ttft.py](report_ttft.py) | 汇总 TTFT、记录历史、生成飞书报告 |
| [perf_test/](perf_test/) | 与仓库 `perf_test/new/` 同步的 `run.sh` 和两个后端配置模板，daily 调用本目录内的副本 |
| [baseline/baseline.csv](baseline/baseline.csv) | LMCache、YRCache 两组人工基线，按 Case 和场景匹配 |
| `$DAILY_HOME/data/` | 默认存放 `daily.env`、`feishu-test.env` 和跨批次历史 `yrcache_history.csv` |
| `$DAILY_HOME/runs/run.<批次ID>/` | 每次运行的 wheel、日志、本批汇总和逐 Case 结果 |
| `$DAILY_HOME/wheels/` | 单独执行构建脚本时的产物，可通过 `WHEEL_OUTPUT_DIR` 更改 |

从旧版升级时，先暂停写入，核对并迁移原有历史、批次、构建产物和定时日志。已有 `daily.env` 会覆盖脚本默认值，请同步检查 `PERF_DATA_DIR`、`PERF_RUNS_DIR` 和 crontab 日志路径。确认迁移完整后再清理旧目录。
