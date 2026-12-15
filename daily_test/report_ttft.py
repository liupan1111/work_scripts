import argparse
import csv
from datetime import date, datetime, timedelta, timezone
from html import escape
from importlib.metadata import PackageNotFoundError, metadata, version as package_version
import json
import math
import os
from pathlib import Path
import re
import sys
from tempfile import NamedTemporaryFile
from urllib.error import HTTPError
from urllib.request import Request, urlopen


BEIJING_TIME = timezone(timedelta(hours=8))
HISTORY_REQUIRED_FIELDS = (
    "run_id", "run_at", "build_number", "commit", "case", "scenario", "yrcache_avg_ttft_ms", "status",
)
HISTORY_FIELDS = (
    *HISTORY_REQUIRED_FIELDS, "branch", "package_commit", "vllm_version", "evalscope_version", "reason",
)
BASELINE_REQUIRED_FIELDS = ("case", "scenario", "lmcache_avg_ttft_ms")
BASELINE_FIELDS = (*BASELINE_REQUIRED_FIELDS, "yrcache_baseline_avg_ttft_ms")
RECORDED_STATUSES = ("ok", "unverified_metrics", "completed_unverified")
REPORT_TITLE = "YRCache性能测试日报"
LMCACHE_BASELINE = "vLLM 0.24.0 + LMCache 0.5.3"
YRCACHE_BASELINE = "vLLM 0.24.0 + YRCache 1.9.0"
REPORT_NOTE = "平均 TTFT（ms）"
# 按拓扑表整理，名称描述目标场景。每个 daily 用例只显示一行。
DAILY_CASES = {
    "case10": "Case 10 单卡+本地盘全命中+含内存淘汰（YRCache 典型优势 case-1）",
    "case4": "Case 4 单卡+本地盘全命中+不含内存淘汰",
    "case7": "Case 7 双卡+本地盘全命中+不含内存淘汰",
    "case5": "Case 5 单卡+内存全命中+有配本地盘",
    "case6": "Case 6 单卡+内存全命中+没配本地盘",
    "case8": "Case 8 单卡+60%内存命中",
    "case9": "Case 9 双卡+60%内存命中",
}


def read_csv(path, fields):
    try:
        with path.open(encoding="utf-8-sig", newline="") as stream:
            reader = csv.DictReader(stream, strict=True)
            if reader.fieldnames is None:
                return []
            missing = [field for field in fields if field not in reader.fieldnames]
            if missing:
                raise ValueError(f"{path} 缺少列 {', '.join(missing)}")
            rows = list(reader)
    except FileNotFoundError:
        return []
    if any(None in row or any(row[field] is None for field in fields) for row in rows):
        raise ValueError(f"{path} 中有记录的列数与表头不符")
    return rows


def valid_label(label):
    return isinstance(label, str) and not any(char in label for char in "\r\n|")


def result_key(row):
    case_name = row["case"]
    scenario = row["scenario"]
    if not valid_label(case_name) or not case_name.strip() or not valid_label(scenario):
        raise ValueError("case 和 scenario 须为单行文本，case 须有值")
    case_name = case_name.strip()
    if re.fullmatch(r"case[1-9]\d*-.*", case_name):
        case_name = case_name.split("-", 1)[0]
    return case_name, scenario.strip()


def valid_ttft(value):
    if isinstance(value, bool):
        return ""
    try:
        number = float(value)
    except (TypeError, ValueError, OverflowError):
        return ""
    return str(value).strip() if math.isfinite(number) and number > 0 else ""


def measurement_report(backend_dir):
    reports = list((backend_dir / "measure").rglob("benchmark_summary.json"))
    if len(reports) != 1:
        return "", {}
    def load(path):
        try:
            data = json.loads(path.read_text())
        except (ValueError, OSError):
            return {}
        return data if isinstance(data, dict) else {}

    report = reports[0]
    args = load(report.with_name("benchmark_args.json"))
    # 两类正式负载的最短输入分别是整段输入、共享前缀加最短后缀。
    try:
        length = int(args["min_prompt_length"]) + int(args.get("prefix_length") or 0)
    except (KeyError, TypeError, ValueError):
        length = None
    workload = dict(requests=args.get("number"), input_tokens_per_request=length,
                    output_tokens_per_request=args.get("max_tokens"), concurrency=args.get("parallel"))
    return valid_ttft(load(report).get("Avg TTFT (ms)")), workload


def batch_results(run_dir):
    batches = list(run_dir.glob("*_perf_test-result*"))
    if not batches:
        raise ValueError("本批未生成结果目录")
    if len(batches) != 1:
        raise ValueError(f"本次目录应有一个集成测试批次，实际 {len(batches)} 个")
    batch = batches[0]
    workload = ("requests", "input_tokens_per_request", "output_tokens_per_request", "concurrency")
    fields = ("case", "backend", "status", "reason", *workload, "avg_ttft_ms")
    by_case = {}
    for row in read_csv(batch / "summary.csv", fields):
        if row["backend"] != "yrcache":
            continue
        name = row["case"]
        if not re.fullmatch(r"case[1-9]\d*", name) or name in by_case:
            raise ValueError(f"summary.csv 有意外或重复的 YRCache 记录 {name}")
        by_case[name] = row

    results = []
    if not by_case:
        raise ValueError("本批未生成 YRCache 结果（summary.csv 缺失、为空或无 YRCache 行）")
    for name, row in by_case.items():
        backend_dir = batch / name / "yrcache"
        ttft = valid_ttft(row.get("avg_ttft_ms"))
        parameters = row
        status = {"PASS": "ok", "UNVERIFIED": "unverified"}.get(row.get("status"), "failed")
        if row["status"] == "COMPLETED" and row.get("verification_status") == "SKIPPED":
            status = "completed_unverified"
        if status == "unverified" and row.get("optional_metrics_only") == "1":
            status = "unverified_metrics"
        reasons = [row.get("reason") or (row.get("status", "") if status not in ("ok", "completed_unverified") else "")]

        if not ttft:
            try:
                detail = read_csv(backend_dir / "result.csv", ("backend", "avg_ttft_ms"))
            except (OSError, ValueError, csv.Error):
                detail = []
            if len(detail) == 1 and detail[0]["backend"] == "yrcache":
                ttft = valid_ttft(detail[0]["avg_ttft_ms"])
            if not ttft:
                ttft, _ = measurement_report(backend_dir)

        try:
            n, length, output, concurrency = (int(parameters[k]) for k in workload)
            if min(n, length, output, concurrency) < 1:
                raise ValueError
            size = f"{length // 1024}k" if length % 1024 == 0 else str(length)
            suffix = "" if output == 100 else f"-out{output}"
            scenario = f"{n}-{size}-c{concurrency}{suffix}"
        except (KeyError, TypeError, ValueError):
            scenario = ""
            if status in RECORDED_STATUSES:
                status = "failed"
            reasons.append("用例负载参数缺失或无效")

        if not ttft and status in RECORDED_STATUSES:
            status = "failed"
            reasons.append("测量记录缺少有效平均 TTFT")
        results.append((name, scenario, ttft, status, "；".join(filter(None, reasons))))
    return results


def read_build_info(path):
    if not path:
        return "", "", ""
    try:
        info = json.loads(Path(path).read_text(encoding="utf-8"))
        build_number = str(info["build_number"])
        commit = info["commit"]
        if not build_number.isdecimal() or not valid_label(commit) or not commit.strip():
            raise ValueError("构建号或 commit 无效")
        ref = info.get("requested_ref")
        branch = ref.strip() if valid_label(ref) else ""
        return build_number, branch, commit.strip()
    except (OSError, ValueError, TypeError, KeyError) as exc:
        print(f"无法读取 wheel 构建元数据（{exc}）", file=sys.stderr)
        return "", "", ""


def read_package_commit():
    try:
        # pip -v show 在 Project-URLs 下显示 wheel 中的这些字段。
        project_urls = metadata("yrcache").get_all("Project-URL", [])
    except (PackageNotFoundError, OSError, ValueError) as exc:
        print(f"无法读取 YRCache 包元数据（{type(exc).__name__}）", file=sys.stderr)
        return ""

    for entry in project_urls:
        label, _, value = entry.partition(",")
        commit = value.strip()
        if label.strip().casefold() == "commit" and commit and valid_label(commit):
            return commit
    print("YRCache 包元数据缺少 Commit 字段", file=sys.stderr)
    return ""


def read_package_version(name):
    try:
        return package_version(name) or ""
    except (PackageNotFoundError, OSError, ValueError):
        return ""


def write_history(path, rows):
    # 总控持有历史文件锁。原子替换让日报可以读取最后一份完整的 CSV。
    temporary = None
    try:
        with NamedTemporaryFile(
            mode="w", encoding="utf-8", newline="", dir=path.parent,
            prefix=".yrcache-history-", delete=False,
        ) as stream:
            temporary = Path(stream.name)
            writer = csv.DictWriter(stream, fieldnames=HISTORY_FIELDS)
            writer.writeheader()
            writer.writerows(rows)
            stream.flush()
            os.fsync(stream.fileno())
        temporary.replace(path)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)


def record_run(history_path, run_dir, missing_case_status, build_metadata, runner_exit_code=0):
    previous = read_csv(history_path, HISTORY_REQUIRED_FIELDS)
    run_id = run_dir.name
    rows = [row for row in previous if row["run_id"] == run_id]
    if rows:
        print(f"历史已包含 {run_id}")
    else:
        run_at = datetime.now(BEIJING_TIME).isoformat()
        build_number, branch, commit = read_build_info(build_metadata)
        packages = {}
        if missing_case_status == "failed":
            packages = {
                "package_commit": read_package_commit(),
                "vllm_version": read_package_version("vllm"),
                "evalscope_version": read_package_version("evalscope"),
            }
            try:
                results = batch_results(run_dir)
            except (OSError, ValueError, csv.Error) as exc:
                print(f"读取本批结果失败：{exc}", file=sys.stderr)
                status = "run_failed" if runner_exit_code else "failed"
                exit_detail = f"。run.sh 退出码 {runner_exit_code}" if runner_exit_code else ""
                results = [("批次", "", "", status, f"{exc}{exit_detail}，详见 {run_dir / 'runner.log'}")]
            else:
                if runner_exit_code:
                    reason = f"run.sh 退出码 {runner_exit_code}，详见 {run_dir / 'runner.log'}"
                    results.append(("批次", "", "", "run_failed", reason))
        else:
            results = [("批次", "", "", missing_case_status, "详见本批构建和安装日志")]
        rows = [
            {
                "run_id": run_id,
                "run_at": run_at,
                "build_number": build_number,
                "branch": branch,
                "commit": commit,
                **packages,
                "case": case_name,
                "scenario": scenario,
                "yrcache_avg_ttft_ms": ttft,
                "status": status,
                "reason": reason,
            }
            for case_name, scenario, ttft, status, reason in results
        ]
        write_history(history_path, previous + rows)
        print(f"已记录 {len(rows)} 条 YRCache 历史，文件 {history_path}")

    return int(any(row["status"] not in RECORDED_STATUSES or not row["build_number"] or not row["commit"] for row in rows))


def read_baseline(path):
    lmcache, yrcache, states = {}, {}, {}
    for row in read_csv(path, BASELINE_REQUIRED_FIELDS):
        key = result_key(row)
        if key in lmcache:
            raise ValueError(f"{path} 的 case 和 scenario 重复（{' / '.join(key)}）")
        for column, baseline in zip(BASELINE_FIELDS[2:], (lmcache, yrcache)):
            value = (row.get(column) or "").strip()
            if value:
                try:
                    number = float(value)
                    if not math.isfinite(number) or number < 0:
                        raise ValueError
                except ValueError:
                    raise ValueError(
                        f"{path} 中 {' / '.join(key)} 的 {column} 须为非负数"
                    ) from None
            baseline[key] = value
        states[key] = (row.get("lmcache_status", ""), row.get("yrcache_status", ""))
    return lmcache, yrcache, states


def latest_run(history, report_date):
    runs = {}
    for row in history:
        if row["status"] in ("build_failed", "install_failed"):
            continue
        run_at = datetime.fromisoformat(row["run_at"])
        if run_at.tzinfo is None:
            raise ValueError(f"{row['run_id']} 的运行时间缺少时区")
        if run_at.astimezone(BEIJING_TIME).date() == report_date:
            run, _ = runs.setdefault((run_at, row["run_id"]), ({}, row))
            run[result_key(row)] = row
    return runs[max(runs)] if runs else ({}, {})


def comparison_rows(sources, baseline_states):
    lmcache, yrcache, previous, current = sources
    # 同一批中每个 Case 只执行一次，完整场景仍用于匹配基线。
    today = {key[0]: key for key in current}
    yesterday = {key[0]: key for key in previous}
    rows = []
    for case, label in DAILY_CASES.items():
        current_key = today.get(case)
        previous_key = yesterday.get(case)
        key = current_key or previous_key
        baseline_key = key
        output_note = ""
        if key not in baseline_states:
            # 旧记录省略 out100。仅当其他参数相同且基线唯一时，显示不同输出长度的参考值。
            workload = re.sub(r"-out[0-9]+$", "", key[1]) if key else ""
            candidates = [
                item for item in baseline_states
                if item[0] == case and (not workload or re.sub(r"-out[0-9]+$", "", item[1]) == workload)
            ]
            if len(candidates) == 1:
                baseline_key = candidates[0]
                if workload:
                    match = re.search(r"-out([0-9]+)$", baseline_key[1])
                    output_note = "out" + (match[1] if match else "100")
        rows.append({
            "scenario": label,
            "baseline": lmcache.get(baseline_key, ""),
            "yrcache_baseline": yrcache.get(baseline_key, ""),
            "states": baseline_states.get(baseline_key, ("", "")),
            "note": output_note,
            "previous": previous.get(previous_key),
            "current": current.get(current_key) or current.get(("批次", "")),
            "previous_ref": lmcache.get(previous_key, ""),
            "current_ref": lmcache.get(current_key, ""),
        })
    return rows


def compared_ttft(value, baseline, *, markdown=False):
    displayed = value or "无结果"
    if markdown:
        displayed = escape(displayed, quote=False)
    if not value or not baseline:
        return displayed
    try:
        reference = float(baseline)
        change = (float(value) - reference) / reference * 100
    except (ValueError, ZeroDivisionError, OverflowError):
        return displayed
    if not math.isfinite(change):
        return displayed
    change = round(change, 1)
    percent = f"{change:+.1f}%" if change else "0.0%"
    if markdown:
        color = "red" if change > 0 else "green" if change < 0 else "grey"
        return f"{displayed}<br><font color='{color}'>{percent}</font>"
    return f"{displayed} ({percent})"


def history_cell(row, baseline, *, markdown=False):
    if not row:
        return "无结果"
    text = compared_ttft(valid_ttft(row.get("yrcache_avg_ttft_ms")), baseline, markdown=markdown)
    label = {"failed": "FAIL", "unverified": "UNVERIFIED", "unverified_metrics": "部分指标未验证",
             "build_failed": "构建失败", "install_failed": "安装失败"}.get(row["status"])
    if row["status"] == "run_failed":
        return "本批执行异常"
    if label:
        text += ("<br>" if markdown else " ") + f"[{label}]"
    return text


def baseline_cell(text, status):
    return f"{text} [{status}]" if status == "UNVERIFIED" else text


def display_rows(rows, *, markdown=False):
    for row in rows:
        baseline, old = row["baseline"], row["yrcache_baseline"]
        lm_status, yr_status = row["states"]
        note = f" ({row['note']})" if row["note"] else ""
        yr = compared_ttft(old, baseline, markdown=markdown)
        yield {
            "scenario": row["scenario"],
            "baseline": baseline_cell(baseline + note if baseline else "无结果", lm_status),
            "yrcache_baseline": baseline_cell(yr + note if old else yr, yr_status),
            "previous": history_cell(row["previous"], row["previous_ref"], markdown=markdown),
            "current": history_cell(row["current"], row["current_ref"], markdown=markdown),
        }


def format_daily_report(rows, version, yesterday, report_date):
    lines = [
        REPORT_TITLE,
        f"日报日期 {report_date}（北京时间）",
        f"YRCache 分支: {version.get('branch') or '无结果'}",
        f"Commit: {version.get('package_commit') or '无结果'}",
        f"vLLM 版本: {version.get('vllm_version') or '无结果'}",
        f"EvalScope 版本: {version.get('evalscope_version') or '无结果'}",
        REPORT_NOTE,
        "",
        f"用例 / 场景 | {LMCACHE_BASELINE} | {YRCACHE_BASELINE} | {yesterday} | {report_date}",
    ]
    for row in display_rows(rows):
        lines.append(" | ".join(row.values()))
    return "\n".join(lines)


def version_column(version, fields):
    lines = []
    for label, key in fields:
        value = escape(version.get(key) or "无结果", quote=False).replace("`", "&#96;")
        lines.append(f"**{label}:** `{value}`")
    return {
        "tag": "column",
        "width": "weighted",
        "weight": 1,
        "vertical_align": "top",
        "elements": [{"tag": "markdown", "content": "<br>".join(lines)}],
    }


def format_daily_card(rows, version, yesterday, report_date):
    columns = [
        ("scenario", "用例 / 场景", "text", "auto", "left"),
        ("baseline", LMCACHE_BASELINE, "text", "16%", "right"),
        ("yrcache_baseline", YRCACHE_BASELINE, "markdown", "16%", "right"),
        ("previous", str(yesterday), "markdown", "15%", "right"),
        ("current", str(report_date), "markdown", "15%", "right"),
    ]
    elements = [
        {
            "tag": "column_set",
            "flex_mode": "none",
            "columns": [
                version_column(version, (("YRCache 分支", "branch"), ("Commit", "package_commit"))),
                version_column(version, (("vLLM 版本", "vllm_version"), ("EvalScope 版本", "evalscope_version"))),
            ],
        },
        {"tag": "markdown", "content": REPORT_NOTE},
    ]
    if rows:
        elements.append({
            "tag": "table",
            "page_size": 10,
            "row_height": "auto",
            "row_max_height": "112px",
            "freeze_first_column": True,
            "header_style": {
                "background_style": "grey", "bold": True, "lines": 2, "text_align": "center",
            },
            "columns": [
                {"name": name, "display_name": title, "data_type": kind, "width": width, "horizontal_align": align}
                for name, title, kind, width, align in columns
            ],
            "rows": list(display_rows(rows, markdown=True)),
        })
    else:
        elements.append({"tag": "markdown", "content": "无结果"})
    return {
        "schema": "2.0",
        "config": {"update_multi": True, "width_mode": "fill"},
        "header": {
            "template": "blue",
            "title": {"tag": "plain_text", "content": REPORT_TITLE},
            "subtitle": {"tag": "plain_text", "content": f"{report_date}（北京时间）"},
        },
        "body": {"elements": elements},
    }


def send_feishu(webhook, card):
    payload = {"msg_type": "interactive", "card": card}
    try:
        request = Request(
            webhook,
            data=json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode("utf-8"),
            headers={"Content-Type": "application/json; charset=utf-8"},
            method="POST",
        )
        with urlopen(request, timeout=15) as response:
            result = json.load(response)
    except HTTPError as exc:
        raise RuntimeError(f"HTTP {exc.code}") from None
    except (OSError, ValueError) as exc:
        raise RuntimeError(type(exc).__name__) from None

    code = result.get("code", result.get("StatusCode")) if isinstance(result, dict) else None
    if type(code) is not int:
        raise RuntimeError("未取得机器人回执")
    if code != 0:
        raise RuntimeError(f"机器人错误码 {code}")


def daily_report(history_path, baseline_path, report_date, run_id):
    history = read_csv(history_path, HISTORY_REQUIRED_FIELDS)
    if run_id:
        selected = [row for row in history if row["run_id"] == run_id]
        if not selected:
            raise ValueError(f"本批 {run_id} 未入库，无法生成本批日报")
        version = selected[0]
        report_date = datetime.fromisoformat(version["run_at"]).astimezone(BEIJING_TIME).date()
        current = {result_key(row): row for row in selected}
    else:
        report_date = date.fromisoformat(report_date) if report_date else datetime.now(BEIJING_TIME).date()
        current, version = latest_run(history, report_date)
    yesterday = report_date - timedelta(days=1)
    previous, _ = latest_run(history, yesterday)
    lmcache, yrcache, states = read_baseline(baseline_path)
    rows = comparison_rows((lmcache, yrcache, previous, current), states)
    print(format_daily_report(rows, version, yesterday, report_date))

    webhook = os.environ.get("FEISHU_WEBHOOK")
    if webhook:
        try:
            send_feishu(webhook, format_daily_card(rows, version, yesterday, report_date))
        except RuntimeError as exc:
            print(f"飞书发送失败（{exc}）", file=sys.stderr)
            return 1
    else:
        print("已输出日报预览。设置 FEISHU_WEBHOOK 后可发到飞书群", file=sys.stderr)
    return 0


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="command", required=True)
    record = commands.add_parser("record")
    record.add_argument("data_dir", type=Path)
    record.add_argument("run_dir", type=Path)
    record.add_argument("missing_case_status", choices=("build_failed", "install_failed", "failed"))
    record.add_argument("build_metadata")
    record.add_argument("--runner-exit-code", type=int, default=0)
    daily = commands.add_parser("daily")
    daily.add_argument("data_dir", type=Path)
    daily.add_argument("report_date")
    daily.add_argument("--run-id")
    args = parser.parse_args()

    history_path = args.data_dir / "yrcache_history.csv"
    baseline_path = Path(__file__).resolve().parent / "baseline" / "baseline.csv"
    try:
        args.data_dir.mkdir(parents=True, exist_ok=True)
        if args.command == "record":
            return record_run(history_path, args.run_dir, args.missing_case_status, args.build_metadata, args.runner_exit_code)
        if not baseline_path.is_file():
            raise FileNotFoundError(f"缺少套件人工基线 {baseline_path}")
        return daily_report(history_path, baseline_path, args.report_date, args.run_id)
    except (csv.Error, OSError, ValueError, OverflowError) as exc:
        print(f"TTFT 数据处理失败（{exc}）", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
