#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
moda_load_config

output=${MODA_PREBUILT:?请指定编译产物路径}
workflow_file="${MODA_WORKFLOW_FILE:-macos.yml}"
test_command="${MODA_TEST_COMMAND:-bash Tests/run.sh}"
mkdir -p "$(dirname "$output")"

# 只复用本仓库 main 推送后通过整套检查的同一提交。PR 和手动运行不能提供发布产物。
restore() {
    local api="repos/$GITHUB_REPOSITORY/actions" run artifact id digest sha archive
    run=$(gh api "$api/workflows/${workflow_file}/runs?event=push&branch=main&status=success&head_sha=$GITHUB_SHA&per_page=1" \
        --jq '.workflow_runs[0] | select(.head_repository.id == .repository.id and .head_branch == "main" and .event == "push" and .conclusion == "success") | .id') || return 1
    [[ "$run" =~ ^[0-9]+$ ]] || return 1
    artifact=$(gh api "$api/runs/$run/artifacts?name=${MODA_ARTIFACT_NAME}" \
        --jq '.artifacts[] | select(.expired == false) | [.id, .digest, .workflow_run.head_sha] | @tsv') || return 1
    read -r id digest sha <<< "$artifact"
    [[ "$id" =~ ^[0-9]+$ && "$sha" == "$GITHUB_SHA" && "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
    archive="$RUNNER_TEMP/${MODA_APP_SLUG}-$id.zip"
    gh api "$api/artifacts/$id/zip" > "$archive" || return 1
    [[ "sha256:$(shasum -a 256 "$archive" | cut -d' ' -f1)" == "$digest" ]] || return 1
    rm -rf "$(dirname "$output")"
    mkdir -p "$(dirname "$output")"
    unzip -o -q "$archive" -d "$(dirname "$output")" || return 1
    [[ -f "$output" ]] || return 1
    chmod 755 "$output"
    [[ $(lipo -archs "$output") == arm64 ]] || return 1
    echo "已校验并复用 main 运行 $run 的编译产物。"
}

if [[ "${1:-}" == --reuse ]] && restore; then
    exit 0
fi

unset GH_TOKEN
echo "运行测试并编译 Apple 芯片版本。"
sparkle=$(bash "$SCRIPT_DIR/sparkle.sh")
trap 'rm -rf "$sparkle"' EXIT
rm -rf "$(dirname "$output")"/*.bundle
if [[ "${MODA_BUILD_MODE:-swiftc}" == "swiftpm" ]]; then
    # SwiftPM 会共用全局缓存目录（~/Library/Caches/org.swift.swiftpm），串行执行避免冷缓存并发写入冲突。
    bash -c "$test_command"
    bash "$SCRIPT_DIR/compile.sh" "$sparkle" "$output" "$(dirname "$output")"
else
    bash -c "$test_command" &
    test_pid=$!
    status=0
    bash "$SCRIPT_DIR/compile.sh" "$sparkle" "$output" "$(dirname "$output")" || status=$?
    wait "$test_pid" || status=$?
    exit "$status"
fi
