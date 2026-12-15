#!/usr/bin/env bash
set +x
set -euo pipefail

# 默认值来自 YRCacheAutotest 的 config.yaml。运行时无需项目文件。
job_name=yrcache-venv
vllm_version=0.30.0
compute_version=89
venv_root=/workspace/
branch=${AUTOTEST_YRCACHE_REF:-release-1.9.x}
expected_commit=${AUTOTEST_YRCACHE_COMMIT:-}
wheel_name=${WHEEL_NAME:-yrcache-1.9.2-cp312-cp312-linux_x86_64.whl}
wait_timeout=${JENKINS_TIMEOUT:-3600}
poll_interval=${JENKINS_POLL_INTERVAL:-10}

usage() {
    cat <<'HELP'
用法：bash build_vllm_wheel.sh

构建并下载供 vLLM 使用的 YRCache wheel。stdout 输出归档 wheel 的绝对路径，
进度和错误输出到 stderr。

依赖 Bash、curl、jq、unzip，以及 sha256sum 或 shasum。
新增构建时从 BUILD_PASSWORD 取编译机密码，交互运行也可按提示输入。
Jenkins 默认使用匿名访问，启用鉴权时可设置 JENKINS_USER 和 JENKINS_API_TOKEN
（也可用 JENKINS_PASSWORD）。

可选环境变量：
  WHEEL_OUTPUT_DIR             指定本地输出目录，单独构建默认写入 $DAILY_HOME/wheels
  WHEEL_NAME                   指定本地 wheel 文件名
  AUTOTEST_YRCACHE_REF          覆盖 YRCache 分支
  AUTOTEST_YRCACHE_COMMIT       校验完整 40 位 commit，并可复用同 commit 的成功构建
  JENKINS_URL                  覆盖 Jenkins 基址
  WHEEL_DOWNLOAD_URL           覆盖 wheel 下载基址
  JENKINS_TIMEOUT              等待构建的秒数，默认 3600
  JENKINS_POLL_INTERVAL        轮询间隔的秒数，默认 10
HELP
}

fail() {
    printf '错误：%s\n' "$*" >&2
    exit 1
}

log() {
    printf '%s\n' "$*" >&2
}

if [[ $# == 1 && ( $1 == --help || $1 == -h ) ]]; then
    usage
    exit 0
fi
[[ $# == 0 ]] || fail '请运行 bash build_vllm_wheel.sh --help 查看用法'
for tool in curl jq unzip; do
    command -v "$tool" >/dev/null || fail "缺少依赖 $tool"
done
if command -v sha256sum >/dev/null; then
    hash_command=(sha256sum)
elif command -v shasum >/dev/null; then
    hash_command=(shasum -a 256)
else
    fail '缺少 sha256sum 或 shasum'
fi

expected_commit=$(printf '%s' "$expected_commit" | tr 'A-F' 'a-f')
[[ -z $expected_commit || $expected_commit =~ ^[0-9a-f]{40}$ ]] ||
    fail 'AUTOTEST_YRCACHE_COMMIT 必须是完整的 40 位 Git commit'
[[ $wheel_name =~ ^[a-zA-Z0-9][a-zA-Z0-9_.+-]*\.whl$ ]] || fail 'WHEEL_NAME 必须是单个 .whl 文件名'
[[ $wait_timeout =~ ^[1-9][0-9]{0,8}$ && $poll_interval =~ ^[1-9][0-9]{0,8}$ ]] ||
    fail 'JENKINS_TIMEOUT 和 JENKINS_POLL_INTERVAL 必须是正整数秒数'

# daily 传入本批 wheels 目录，单独构建时归档到运行根目录。
umask 077
daily_home=${DAILY_HOME:-/workspaces/85-perf_daily}
output_dir=${WHEEL_OUTPUT_DIR:-"$daily_home/wheels"}
mkdir -p -- "$output_dir"
output_dir=$(CDPATH='' cd -- "$output_dir" && pwd -P)

# 临时响应、表单和凭据使用私有目录，清理仅限本次运行创建的文件。
work_dir=$(mktemp -d "$output_dir/.vllm-wheel.XXXXXXXX")
trap 'rm -rf -- "$work_dir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

jenkins_url=${JENKINS_URL:?请配置 JENKINS_URL}
download_url=${WHEEL_DOWNLOAD_URL:?请配置 WHEEL_DOWNLOAD_URL}
compiler_host=${COMPILER_HOST:?请配置 COMPILER_HOST}
jenkins_url=${jenkins_url%/}
download_url=${download_url%/}
job_url="$jenkins_url/job/$job_name"
response="$work_dir/response.json"
headers="$work_dir/headers"
cookies="$work_dir/cookies"
auth_config="$work_dir/curl.conf"
crumb_header="$work_dir/crumb"
params_file="$work_dir/params.json"
: > "$cookies"
: > "$auth_config"
: > "$crumb_header"
jenkins_user=${JENKINS_USER:-}
jenkins_secret=${JENKINS_API_TOKEN:-${JENKINS_PASSWORD:-}}
if [[ -n $jenkins_user || -n $jenkins_secret ]]; then
    [[ -n $jenkins_user && -n $jenkins_secret ]] || fail '请同时提供 Jenkins 用户名和凭据'
    auth="$jenkins_user:$jenkins_secret"
    [[ $auth != *$'\n'* && $auth != *$'\r'* ]] || fail 'Jenkins 凭据不能包含换行'
    auth=${auth//\\/\\\\}
    auth=${auth//\"/\\\"}
    printf 'user = "%s"\n' "$auth" > "$auth_config"
fi
unset jenkins_secret auth JENKINS_API_TOKEN JENKINS_PASSWORD

jq -cnS \
    --arg version "$vllm_version" --arg branch "$branch" --arg ip "$compiler_host" \
    --arg compute "$compute_version" --arg venv "$venv_root" \
    '{framework: "vllm", version: $version, branch: $branch, ip_addr: $ip,
      NVCC_COMPUTE_VERSION: $compute, venv_root_path: $venv}' > "$params_file"

# 匹配任务参数时排除密码和临时文件名。旧的固定文件名无法绑定到某次构建。
# shellcheck disable=SC2016
build_filters='
def params:
  [.actions[]?.parameters[]? | {key: .name, value: .value}] | from_entries;
def source_commit:
  [.actions[]?.lastBuiltRevision?.SHA1? | strings | select(length > 0) | ascii_downcase]
  | unique
  | if length == 1 and (.[0] | test("^[0-9a-f]{40}$")) then .[0] else "" end;
def matches($expected):
  params as $actual
  | ($actual.target_file_name | tostring | test("^autotest-v2-[a-zA-Z0-9_.-]+\\.whl$"))
    and all($expected | to_entries[]; .value == ($actual[.key] | tostring));
'

request() {
    curl -q --silent --show-error --connect-timeout 10 \
        --proto '=http,https' --proto-redir '=http,https' "$@"
}

jenkins_request() {
    status=$(request --config "$auth_config" --cookie "$cookies" --cookie-jar "$cookies" \
        --max-time 30 --output "$response" --dump-header "$headers" --write-out '%{http_code}' "$@")
}

get_json() {
    jenkins_request "$@" || fail 'Jenkins 查询失败'
    [[ $status == 200 ]] || fail "Jenkins 查询返回 HTTP $status"
}

get_builds() {
    get_json --get --data-urlencode \
        'tree=builds[number,queueId,building,result,actions[parameters[name,value],lastBuiltRevision[SHA1]]]{0,100}' \
        "$job_url/api/json"
}

select_reusable() {
    local own_queue=${1:-} candidates phase number filename wheel_status
    selected_build=
    selected_queue=
    get_builds
    candidates=$(jq -r --slurpfile expected "$params_file" \
        --arg commit "$expected_commit" --arg own "$own_queue" "$build_filters"'
        .builds[]?
        | select((.queueId | tostring) != $own and matches($expected[0]))
        | source_commit as $actual_commit
        | select($commit == "" or $actual_commit == "" or $commit == $actual_commit)
        | params.target_file_name as $filename
        | if .building == true and
             ($commit == "" or $actual_commit != "" or ($filename | contains("-" + $commit[:12] + "-")))
          then ["running", .number, $filename]
          elif .result == "SUCCESS" and $commit != "" and $commit == $actual_commit
          then ["completed", .number, $filename]
          else empty end
        | @tsv' "$response")
    while IFS=$'\t' read -r phase number filename; do
        [[ -n $phase ]] || continue
        if [[ $phase == completed ]]; then
            wheel_status=$(request --head --location --max-time 15 --output /dev/null \
                --write-out '%{http_code}' "$download_url/$filename") || continue
            [[ $wheel_status == 200 ]] || continue
        fi
        selected_build=$number
        return
    done <<< "$candidates"

    get_json --get --data-urlencode 'tree=items[id,task[name],actions[parameters[name,value]]]' \
        "$jenkins_url/queue/api/json"
    selected_queue=$(jq -r --slurpfile expected "$params_file" \
        --arg job "$job_name" --arg commit "$expected_commit" --arg own "$own_queue" "$build_filters"'
        first((.items // []) | sort_by(.id)[]
          | select(.task.name == $job and ($own == "" or .id < ($own | tonumber)))
          | select(matches($expected[0]))
          | select($commit == "" or (params.target_file_name | contains("-" + $commit[:12] + "-")))
          | .id) // empty' "$response")
}

sha256() {
    local digest
    digest=$("${hash_command[@]}" < "$1") || fail '计算 SHA256 失败'
    printf '%s\n' "${digest%% *}"
}

get_crumb() {
    jenkins_request "$jenkins_url/crumbIssuer/api/json" || fail 'Jenkins crumb 查询失败'
    # Jenkins API token 免 crumb，匿名或密码会话沿用获取 crumb 时的 cookie。
    case "$status" in
        200)
            jq -r 'select(.crumb and .crumbRequestField) | "\(.crumbRequestField): \(.crumb)"' \
                "$response" > "$crumb_header"
            ;;
        403|404) ;;
        *) fail "Jenkins crumb 查询返回 HTTP $status" ;;
    esac
}

submit_build() {
    local branch_part params_hash commit_part nonce filename location
    if [[ -z ${BUILD_PASSWORD:-} && -t 0 ]]; then
        read -rsp '编译机密码（YRCache.jenkins.params.vllm.password）：' BUILD_PASSWORD ||
            fail '读取编译机密码失败'
        printf '\n' >&2
    fi
    [[ -n ${BUILD_PASSWORD:-} ]] || fail '请通过 BUILD_PASSWORD 提供项目配置中的编译机密码'
    branch_part=$(printf '%s' "$branch" | LC_ALL=C tr -c 'a-zA-Z0-9_.-' '_')
    params_hash=$(sha256 "$params_file")
    commit_part=${expected_commit:-head}
    nonce=$(od -An -N6 -tx1 /dev/urandom | tr -d ' \n')
    filename="autotest-v2-vllm-$vllm_version-${branch_part:0:24}-${params_hash:0:12}-${commit_part:0:12}-$nonce.whl"

    # URL 编码在 jq 内完成，避免把编译机密码放入命令行参数。
    BUILD_PASSWORD=$BUILD_PASSWORD jq -rj --arg filename "$filename" '
        . + {password: env.BUILD_PASSWORD, target_file_name: $filename}
        | to_entries | map((.key | @uri) + "=" + (.value | @uri)) | join("&")
    ' "$params_file" > "$work_dir/form"
    unset BUILD_PASSWORD

    get_crumb
    jenkins_request --header "@$crumb_header" --data-binary "@$work_dir/form" \
        "$job_url/buildWithParameters" || fail '提交 Jenkins 构建失败'
    rm -f -- "$work_dir/form"
    location=$(awk 'tolower($1) == "location:" { sub(/\r$/, ""); value = $2 } END { print value }' "$headers")
    location=${location%%[?#]*}
    [[ $status =~ ^(200|201|302|303)$ && $location =~ /queue/item/([0-9]+)/?$ ]] ||
        fail "Jenkins 未返回可追踪的队列项，HTTP $status"
    submitted_queue=${BASH_REMATCH[1]}
    log "已提交 Jenkins 队列 $submitted_queue"
}

wait_for_build() {
    local deadline=$((SECONDS + wait_timeout)) result remaining
    while (( SECONDS < deadline )); do
        if [[ -n $selected_build ]]; then
            [[ $selected_build =~ ^[0-9]+$ ]] || fail 'Jenkins 构建编号无效'
            get_json "$job_url/$selected_build/api/json"
            result=$(jq -r '.result // empty' "$response")
            if [[ $(jq -r '.building' "$response") != true ]]; then
                [[ $result == SUCCESS ]] || fail "Jenkins 构建 $selected_build 失败（${result:-UNKNOWN}）"
                return
            fi
        else
            [[ $selected_queue =~ ^[0-9]+$ ]] || fail 'Jenkins 队列编号无效'
            jenkins_request "$jenkins_url/queue/item/$selected_queue/api/json" || fail '查询 Jenkins 队列失败'
            case "$status" in
                200)
                    [[ $(jq -r '.cancelled' "$response") != true ]] || fail "Jenkins 队列 $selected_queue 已取消"
                    selected_build=$(jq -r '.executable.number // empty' "$response")
                    ;;
                404)
                    # Jenkins 可能已清除队列记录，只按本次的 queueId 找回构建。
                    get_builds
                    selected_build=$(jq -r --arg queue "$selected_queue" '
                        first(.builds[]? | select((.queueId | tostring) == $queue) | .number) // empty
                    ' "$response")
                    ;;
                *) fail "查询 Jenkins 队列返回 HTTP $status" ;;
            esac
            [[ -z $selected_build ]] || continue
        fi
        remaining=$((deadline - SECONDS))
        if (( remaining > 0 )); then
            sleep "$((remaining < poll_interval ? remaining : poll_interval))"
        fi
    done
    fail "等待 Jenkins 构建超时（$wait_timeout 秒）"
}

metadata_field() {
    awk -v field="$1" '
        { sub(/\r$/, "") }
        /^$/ { exit }
        index(tolower($0), field ":") == 1 {
            sub(/^[^:]+:[[:space:]]*/, "")
            sub(/[[:space:]]+$/, "")
            print
            exit
        }
    ' "$work_dir/METADATA"
}

download_wheel() {
    local actual_commit filename metadata name version downloaded digest archive_dir archive alias previous_sha
    jq -e --slurpfile expected "$params_file" --arg number "$selected_build" "$build_filters"'
        select(.result == "SUCCESS" and (.number | tostring) == $number and matches($expected[0]))
        | {build_number: .number, queue_id: .queueId, commit: source_commit,
           download_filename: params.target_file_name}
    ' "$response" > "$work_dir/build-info.json" || fail 'Jenkins 构建状态或参数与本次请求不符'
    actual_commit=$(jq -r '.commit' "$work_dir/build-info.json")
    [[ -n $actual_commit ]] || fail 'Jenkins 没有提供唯一的实际源码 commit'
    [[ -z $expected_commit || $actual_commit == "$expected_commit" ]] ||
        fail "实际源码 commit $actual_commit 与指定 commit 不符"
    filename=$(jq -r '.download_filename' "$work_dir/build-info.json")
    downloaded="$work_dir/download.whl"
    log "下载 Jenkins 构建 $selected_build 的产物（commit $actual_commit）"
    request --fail --location --max-time 600 --output "$downloaded" \
        "$download_url/$filename" || fail '下载 wheel 失败'
    metadata=$(unzip -Z -1 "$downloaded" '*.dist-info/METADATA' 2>/dev/null) ||
        fail '下载产物缺少 wheel METADATA'
    [[ -n $metadata && $metadata != *$'\n'* ]] || fail 'wheel METADATA 不唯一'
    unzip -p "$downloaded" '*.dist-info/METADATA' > "$work_dir/METADATA" ||
        fail '无法读取 wheel METADATA'
    name=$(metadata_field name | tr '[:upper:]' '[:lower:]')
    version=$(metadata_field version)
    [[ $name == yrcache && -n $version ]] || fail '下载产物不是有效的 YRCache wheel'

    digest=$(sha256 "$downloaded")
    archive_dir="$output_dir/jenkins/$selected_build/$digest"
    archive="$archive_dir/$wheel_name"
    jq --slurpfile parameters "$params_file" --arg url "$job_url/$selected_build/" \
        --arg path "$archive" --arg sha "$digest" --arg version "$version" \
        --argjson reused "$reused" '
        . + {build_url: $url, requested_ref: $parameters[0].branch, framework: "vllm",
             framework_version: $parameters[0].version, path: $path, sha256: $sha,
             package_version: $version, reused: $reused, parameters: $parameters[0]}
    ' "$work_dir/build-info.json" > "$work_dir/metadata.json"

    # 先归档完整下载，再原子更新当前 wheel；保留其他工具留下的旧 wheel。
    mkdir -p -- "$archive_dir"
    mv -f -- "$downloaded" "$archive"
    mv -f -- "$work_dir/metadata.json" "${archive%.whl}.build.json"
    alias="$output_dir/$wheel_name"
    [[ ! -d $alias ]] || fail "wheel 输出路径被目录占用：$alias"
    if [[ -f $alias ]]; then
        cp -- "$alias" "$work_dir/previous.whl"
        previous_sha=$(sha256 "$work_dir/previous.whl")
        if [[ $previous_sha != "$digest" && ! -f $output_dir/$previous_sha/$wheel_name ]]; then
            mkdir -p -- "$output_dir/$previous_sha"
            mv -f -- "$work_dir/previous.whl" "$output_dir/$previous_sha/$wheel_name"
        fi
    fi
    cp -- "$archive" "$work_dir/current.whl"
    mv -f -- "$work_dir/current.whl" "$alias"
    printf '%s\n' "$archive"
}

log "Jenkins $job_name | vLLM $vllm_version | YRCache $branch"
reused=true
select_reusable
if [[ -z $selected_build && -z $selected_queue ]]; then
    submit_build
    select_reusable "$submitted_queue"
    # 有同时提交的同参数任务时，只取消本次提交的排队项。
    if [[ -n $selected_build || -n $selected_queue ]] &&
        jenkins_request --header "@$crumb_header" --request POST \
            "$jenkins_url/queue/cancelItem?id=$submitted_queue" &&
        [[ $status =~ ^(200|204|302|303)$ ]]; then
        log "已合并本次重复请求 $submitted_queue"
    else
        selected_build=
        selected_queue=$submitted_queue
        reused=false
    fi
fi
if [[ $reused == true ]]; then
    log "复用 Jenkins 构建或排队项 $selected_build$selected_queue"
fi
wait_for_build
download_wheel
