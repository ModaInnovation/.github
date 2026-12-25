# ModaInnovation/.github

[English](README.md)

Moda Innovation 原生 macOS 应用（`modaBar`、`modaShot`、`modaTile`、`modaPaste`）的组织级共享 GitHub Actions Reusable Workflows 与参数化构建、签名、Sparkle 更新清单、发布及公开下载校验基建。

## 目录结构

```text
.github/workflows/
  ci.yml                         # 仓库自测：bash -n、shellcheck 与全部单元测试
  macos-ci.yml                   # CI：并行测试与编译、临时签名打包与发布演练、上传 main 产物
  macos-release.yml              # Release：三 Job 权限隔离（取消重复 CI、无特权构建 -> 特权签名、DMG、Sparkle、GitHub Release 与 R2 发布）
  macos-verify-distribution.yml  # 分发校验：校验 Sparkle appcast.xml（含 Ed25519 验签）、DMG 与官网直链下载
scripts/macos/
  lib.sh                         # 从 Resources/Info.plist 与环境变量加载并校验应用配置
  resolve-env.sh                 # 向 GITHUB_ENV 写入统一应用变量
  sparkle.sh                     # 单一真源：集中锁定 Sparkle 2.11.0 及 SHA-256 校验和
  compile.sh                     # Apple Silicon Release 编译（swiftc / swiftpm / 自定义脚本）
  setup-signing.sh               # 创建本地 / CI 临时自签名钥匙串与身份
  prepare-signing.sh             # CI 正式发布密钥还原至 $RUNNER_TEMP/moda-signing 与证书 SHA-256 指纹锁定
  runner-signing.sh              # 在 GitHub-hosted runner 或自托管一次性虚拟机中配置临时代码签名信任（物理机拒绝执行）
  build.sh                       # 组装未签名 .app（--unsigned），或在本地/演练模式下继续调用签名打包
  unpack-unsigned-app.sh         # 校验未签名应用归档 SHA-256 并防路径穿越/越界链接安全解包
  sign-and-package.sh            # 可信签名与 DMG 打包（嵌入 Sparkle、代码签名、DMG 制作，不执行调用方脚本）
  ci-prepare.sh                  # 安全校验并复用 main 构建产物，或并行测试与编译
  release-version.sh             # 标签校验、旧 appcast 验签、Sparkle 构建号防倒退
  release-notes.sh               # 生成脱敏的 Markdown、HTML（<description>）与摘要发布说明（附注标签 > API > git log > 页脚）
  appcast.sh                     # 挂载 DMG 校验、Ed25519 公私钥配对校验、生成并签发 appcast.xml 与 appcast-r2.xml
  publish.sh                     # Draft 发布、资产上传与 SHA-256 核对、转正 Latest
  upload-r2-release.sh           # 按统一 R2 契约原子同步 DMG、.sha256、appcast.xml 与 latest.json（支持 --r2-only 与公网校验）
  verify-self-update-gate.sh     # 自更新门禁（PR / Release 模式：Sparkle 键、Ed25519 公私钥配对与远端版本递增 fail-closed 校验）
  test-release.sh                # 发布演练：Info.plist / .strings 语法检查 / 签名 / 负面用例 / 构建号防倒退
  verify-distribution.sh         # 公开下载验包（Sparkle feed 与 DMG 真 Ed25519 验签 + SHA-256 + 官网直链）
  local-release.sh               # 本机签名发布模式一键串联脚本
```

## 快速接入示例（Caller Workflow）

生产环境必须将 `@<commit-sha>` 与 `infra_ref: <commit-sha>` 固定到同一 40 位小写提交 SHA；三个可复用工作流均会在入口强校验 `inputs.infra_ref` 格式及其与 `job.workflow_ref` 末尾 `@<ref>` 的一致性。

```yaml
name: macOS

on:
  push:
    branches: ['**']
    tags: ['v*.*.*']
  pull_request:
  workflow_dispatch:
  release:
    types: [released]

permissions:
  contents: read
  actions: read

jobs:
  ci:
    if: github.ref_type != 'tag' && github.event_name != 'release'
    uses: ModaInnovation/.github/.github/workflows/macos-ci.yml@<commit-sha>
    with:
      build_mode: swiftpm
      infra_ref: <commit-sha>

  release:
    # 请将 repository_id 替换为目标公开仓库的数字 ID（相比 repository 名称更防改名/转移漂移）。
    # 推荐（Environment 隔离模式）：将 4 个发布凭据仅存放在受 tag 保护的 macos-release Environment 中
    # （仓级/组织级不放敏感凭据），仅在 release Job 使用 secrets: inherit；ci 与 verify-downloads 严禁使用。
    if: github.event_name == 'push' && github.ref_type == 'tag' && github.repository_id == '1502809902' && vars.MODAPASTE_LOCAL_SIGNING != 'true'
    permissions:
      contents: write
      # 供无检出任务 cancel-duplicate-ci 取消同提交排队中或刚启动的重复 main push CI。
      actions: write
    uses: ModaInnovation/.github/.github/workflows/macos-release.yml@<commit-sha>
    with:
      build_mode: swiftpm
      signing_cert_sha256: '<64位小写SHA-256证书指纹>'
      infra_ref: <commit-sha>
    secrets: inherit

  verify-downloads:
    needs: release
    if: ${{ !cancelled() && (needs.release.result == 'success' || github.event_name == 'release') }}
    permissions:
      contents: read
    uses: ModaInnovation/.github/.github/workflows/macos-verify-distribution.yml@<commit-sha>
    with:
      # 默认运行在 ubuntu-latest（无需 macOS 虚拟机）。
      extra_download_urls: 'https://modainnovation.com/modapaste/download'
      infra_ref: <commit-sha>
```

## 安全架构与权限隔离

- **三 Job 权限隔离（`macos-release.yml`）**：
  - 并行 `cancel-duplicate-ci` Job 运行在 `ubuntu-latest`，仅持 `actions: write`，不绑定 `release_environment`，不接触任何 Secrets，也不检出仓库代码；负责取消同提交排队中或运行 `<60s` 的重复 `main` push CI，保留已完成或运行更久的任务以支持 `--reuse`。
  - `build` Job 仅使用只读权限（`contents: read`、`actions: read`），不绑定 `release_environment`，不接触任何签名证书、Sparkle 私钥或 Cloudflare R2 凭据；先执行快速 `Info.plist` / `*.strings` 静态校验，再通过克隆 SwiftPM 缓存重叠 `swift test` 与 `swift build -c release`，执行 `post_bundle_script` 并组装未签名 `.app`，打包归档后计算 SHA-256 传出。
  - `sign-and-publish` Job 绑定 `release_environment` 与 `contents: write`，严禁执行调用方仓库的任何 `./build.sh`、测试或 `post_bundle_script`；先严格校验未签名产物 SHA-256 并安全解包，仅在 `$RUNNER_TEMP/moda-signing`（`umask 077`）解包签名材料并在 `if: always()` 中清理，最后由受信任共享脚本完成代码签名、DMG 打包、Sparkle 签名、GitHub Release 发布与 R2 同步。
- **上下文与基址锁定**：
  - `macos-release.yml` 内部强制要求 `github.ref_type == 'tag'` 且 `github.repository_owner == 'ModaInnovation'`。
  - R2 上传优先使用按应用前缀隔离的上传代理令牌（`MODA_R2_UPLOAD_TOKEN`），工作流与 `upload-r2-release.sh` 双层严格锁定上传代理基址为 `https://notify.modainnovation.com/internal/r2`，拒绝任意其他外部域名；仅在未提供 `MODA_R2_UPLOAD_TOKEN` 时回退旧直传模式，并继续双层锁定 `CLOUDFLARE_API_BASE_URL=https://api.cloudflare.com/client/v4`。
  - 认证令牌一律通过 `umask 077` / `chmod 600` 临时 header 文件传给 `curl`，严禁出现在命令行参数中，且强制 `--proto '=https' --proto-redir '=https'`。
- **跨平台端到端 Ed25519 验签**：
  - `macos-verify-distribution.yml` 默认运行在 `ubuntu-latest`；`verify-distribution.sh` 通过 `plutil` 或 Python `plistlib` 读取 `SUPublicEDKey`，通过 Python `xml.etree.ElementTree` 解析 `appcast.xml`（拒绝 `<!DOCTYPE`/`<!ENTITY>`），并在 Linux 使用 OpenSSL 3+（`-rawin`）或在 macOS 使用 Swift CryptoKit 完成全量 feed 与 DMG `<enclosure>` Ed25519 验签。
- **可选 Sparkle 归档缓存**：
  - `sparkle.sh` 在下载前检查 `${MODA_SPARKLE_CACHE_DIR:-/opt/moda-cache/sparkle}`，拒绝符号链接并强校验 SHA-256。

## 四仓差异兼容与扩展钩子

应用元数据（`CFBundleName`、`CFBundleIdentifier`、`LSMinimumSystemVersion`、`SUFeedURL`、`SUPublicEDKey`）均直接从调用方仓库的 `Resources/Info.plist` 读取，只需按需传入差异项：

| 仓库 | `extra_resources` | `test_command` | `post_bundle_script` | `extra_download_urls` |
| :--- | :--- | :--- | :--- | :--- |
| `modapaste` | 留空（自动复制） | 默认 `bash Tests/run.sh` | 无 | `https://modainnovation.com/modapaste/download` |
| `modabar` | `modaBarMark.png Coast.jpg` | 默认 `bash Tests/run.sh` | 无 | `https://modainnovation.com/modabar/download` |
| `modatile` | `Coast.jpg` | 默认 `bash Tests/run.sh` | 无 | `https://modainnovation.com/modatile/download` |
| `modashot` | `Lago.jpg Sounds` | `bash Tests/run.sh --ci` | `Scripts/intents.sh`（接收绝对路径 `app work sparkle`） | `https://modainnovation.com/modashot/download` |

说明：
- `Resources/*.lproj` 会在打包时自动复制，且 `test-release.sh` 会对其中所有 `*.strings` 自动执行 `plutil -lint -s` 和逐字节比对。
- 仓库保留本地薄封装 `./build.sh` 与 `./setup-signing.sh` 时，CI 演练和无特权 `build` Job 会分别以完整模式或 `--unsigned` 模式调用，签名阶段完全收口到本仓库受信任的 `scripts/macos/sign-and-package.sh`。

## Secrets 作用域隔离与 R2 上传代理

- `macos-ci.yml` 与 `macos-verify-distribution.yml` **不需要任何 Secrets**（严禁在 `ci` 或 `verify-downloads` Job 使用 `secrets: inherit`）。
- `macos-release.yml` 在 `on.workflow_call.secrets` 中显式声明以下 4 个核心发布 Secret（均为 `required: false`），且 `build` Job 不绑定 `release_environment`、不接触任何 Secrets：
  - `APP_KEYCHAIN_BASE64`：应用正式签名钥匙串（Base64）。
  - `APP_KEYCHAIN_PASSWORD`：应用正式签名钥匙串密码。
  - `SPARKLE_PRIVATE_KEY`：Sparkle Ed25519 私钥。
  - `MODA_R2_UPLOAD_TOKEN`：按应用前缀隔离的 R2 上传代理令牌，向锁定的上传代理地址 `https://notify.modainnovation.com/internal/r2` 依次上传 DMG、`.sha256`、`appcast.xml` 与 `latest.json`（`latest.json` 始终最后上传），不再需要桶级 Cloudflare R2 凭据。
- **两种凭据作用域模式（取决于凭据存放位置）**：
  1. **推荐（Environment 隔离模式）**：GitHub Actions 限制调用可复用工作流的 Job 不能声明 `environment:`，因此在 caller 中写显式 `secrets:` 块只能解析 Repository/Org Secrets，无法解析 `macos-release` Environment Secrets（会静默求值为空串）。将上述 4 个发布凭据**仅存放在受 tag 保护的 `macos-release` Environment 中**（仓级/组织级零敏感凭据），并在 caller 的 `release` Job 使用 `secrets: inherit`，即可在保持 Environment tag 保护的同时仅向 `sign-and-publish` Job 暴露发布凭据。
  2. **备选（Repository 级凭据模式）**：若凭据存放在 Repository 级而非 Environment 中，可在 caller 的 `release` Job 改用显式 `secrets:` 块传参（无需 `secrets: inherit`）：
     ```yaml
     secrets:
       APP_KEYCHAIN_BASE64: ${{ secrets.APP_KEYCHAIN_BASE64 }}
       APP_KEYCHAIN_PASSWORD: ${{ secrets.APP_KEYCHAIN_PASSWORD }}
       SPARKLE_PRIVATE_KEY: ${{ secrets.SPARKLE_PRIVATE_KEY }}
       MODA_R2_UPLOAD_TOKEN: ${{ secrets.MODA_R2_UPLOAD_TOKEN }}
     ```
- **向后兼容过渡**：存量调用方仍可通过 `keychain_base64_secret` / `keychain_password_secret` / `sparkle_private_key_secret` 等可选输入（默认空字符串）或旧直传凭据平滑过渡；当存在 `APP_KEYCHAIN_BASE64` / `APP_KEYCHAIN_PASSWORD` / `MODA_R2_UPLOAD_TOKEN` 时优先使用新配置。

### 证书 SHA-256 指纹校验策略
- `require_signing_cert_sha256` 默认 `true`（默认安全开启）。
- 可通过非机密输入 `signing_cert_sha256` 或显式 Secret `SIGNING_CERT_SHA256` 传入（支持带冒号或纯 64 位十六进制）。
- 仅在存量仓库尚未录入指纹的过渡期，可显式设置 `require_signing_cert_sha256: false`。

## Inputs 与 Secrets 参考

### `macos-ci.yml` Inputs
- `infra_ref`（**必填**）：本仓库共享脚本检出引用，必须为 40 位小写 SHA 且与 `uses:` 中的 `@<commit-sha>` 保持一致。
- `app_name`：可选，默认读取 `Info.plist` 的 `CFBundleName`。
- `build_mode`：编译模式，`swiftc`（默认）或 `swiftpm`。
- `compile_script`：可选，自定义编译脚本路径。
- `test_command`：测试入口命令，默认 `bash Tests/run.sh`。
- `extra_resources`：附加资源路径列表（相对 `Resources/`）。
- `post_bundle_script`：打包后、签名前钩子脚本。
- `expected_feed_url`：可选，覆盖默认 `SUFeedURL` 校验地址（适配自定义更新源域名）。
- `workflow_file`：调用方工作流文件名，默认 `macos.yml`。
- `reuse_on_dispatch`：手动触发时是否复用 `main` 产物，默认 `true`。
- `runs_on` / `developer_dir`：Runner 与 Xcode 路径配置。

### `macos-release.yml` Inputs & Secrets
- `infra_ref`（**必填**）：40 位小写 SHA，与 `uses:` 中的 `@<commit-sha>` 保持一致。
- 继承上述构建参数，另提供：`release_environment`（默认 `macos-release`）、`signing_cert_sha256`、`require_signing_cert_sha256`（默认 `true`）、`release_notes`（默认 `''`，留空时自动生成发布说明），以及仅用于旧调用方平滑迁移的可选输入 `keychain_base64_secret`、`keychain_password_secret`、`sparkle_private_key_secret`、`signing_cert_sha256_secret`（均默认空字符串）。
- Cloudflare R2 同步输入：`r2_public_base_url`（默认 `https://dl.modainnovation.com`）、`r2_app_slug`（默认仓库名小写）、`require_r2_upload`（默认 `false`，未配置凭据时输出 warning 并跳过），以及仅用于旧直传模式兼容的 `r2_bucket`（默认 `moda-releases`）、`r2_account_id_secret`、`r2_api_token_secret`。
- 推荐显式 Secrets：`APP_KEYCHAIN_BASE64`、`APP_KEYCHAIN_PASSWORD`、`SPARKLE_PRIVATE_KEY`、`MODA_R2_UPLOAD_TOKEN`（配合锁定代理地址 `https://notify.modainnovation.com/internal/r2`），以及可选 `SIGNING_CERT_SHA256`。
- 向后兼容 Secrets（仅在未提供上述新显式 Secret 时作为回退）：`KEYCHAIN_BASE64`、`KEYCHAIN_PASSWORD`、`CLOUDFLARE_ACCOUNT_ID`、`CLOUDFLARE_R2_API_TOKEN`、`CLOUDFLARE_API_TOKEN`。

### `macos-verify-distribution.yml` Inputs
- `infra_ref`（**必填**）：40 位小写 SHA，与 `uses:` 中的 `@<commit-sha>` 保持一致。
- `tag`：待验证标签（留空自动取 `release.tag_name` 或 `github.ref_name`）。
- `app_name`：可选应用名。
- `extra_download_urls`：可选官网直链下载 URL 列表（支持 302 跳转至 `dl.modainnovation.com` 或 GitHub Releases）。
- `r2_public_base_url` / `r2_app_slug`：可选 R2 公网基址与 slug 覆盖。
- `runs_on`：Runner 标签（默认 `ubuntu-latest`）。

## 自动发布说明

`scripts/macos/release-notes.sh` 会在 `macos-release.yml` 加载签名凭据之前执行一次，并生成三份已脱敏产物：

- `notes.md` → GitHub Release 正文（经 `publish.sh --notes-file` 传入，同时供飞书发版通知读取摘要）
- `notes.html` → Sparkle `appcast.xml` / `appcast-r2.xml` 的 `<description><![CDATA[...]]></description>`（严格 HTML 转义、安全拆分 `]]>`、`<= 4096` UTF-8 字节）
- `notes.txt` → R2 `latest.json` 的可选 `"releaseNotes"` 字段（`<= 4000` UTF-8 字节与字符，剥离 HTML 注释）

来源严格按以下优先级解析：
1. 显式 `--notes-file` / `MODA_RELEASE_NOTES_FILE` 或非空 `release_notes` / `MODA_RELEASE_NOTES`。
2. 附注 Git 标签正文（仅限 `git cat-file -t refs/tags/<tag> == "tag"`；轻量标签不会作为发布说明）。
3. GitHub Release Notes API（`POST repos/<owner>/<repo>/releases/generate-notes`，离线或无实质内容时静默回退）。
4. `git log <prev_tag>..HEAD --no-merges`（最多 25 条；首次发版取最近 20 条非合并提交），输出在 `## What's New` 下。
5. 简洁双语 Apple 芯片 macOS 15 系统要求页脚（若正文未包含则追加一次，仅在无说明且无提交时单独输出）。

如需为某个版本手写发布说明，请使用附注标签（annotated tag）：

```bash
git tag -a v1.2.3 -m $'## Highlights\n\n- 提升启动速度'
git push origin v1.2.3
```

## 私有仓（如 `modahub`）R2-only 自更新直连复用接口

私有仓库通过固定 40 位 SHA 稀疏检出本仓库 `scripts/macos`（`sparse-checkout: scripts/macos`）后，直接按以下接口复用共享自更新基建（不向公网 `appcast.xml` 或 `Info.plist` 暴露任何私有 GitHub Release URL）：

1. **PR CI 门禁**：
   `bash _moda-infra/scripts/macos/verify-self-update-gate.sh --mode pr --r2-only --plist App/Info.plist --expected-feed-url https://dl.modainnovation.com/modahub/appcast.xml`
2. **Release 前置门禁**（校验公私钥派生一致 + 远端 R2 `appcast.xml` 版本递增，仅 404 且显式 `--allow-initial-release` 放行）：
   `SPARKLE_PRIVATE_KEY=... bash _moda-infra/scripts/macos/verify-self-update-gate.sh --mode release --r2-only --plist App/Info.plist --expected-tag "$TAG"`
3. **签名与 DMG 打包**（`prepare-signing.sh` 支持 `.p12` 证书与 `SIGNING_CERT_SHA256` 指纹锁定；`sign-and-package.sh` 支持 `--pin-leaf-sha1` 显式 `-r` Designated Requirement、保留 `Sparkle.framework` 官方签名不重签、`--dmg-name` 与 `--write-sha256`）：
   `MODA_INFO_PLIST=App/Info.plist bash _moda-infra/scripts/macos/sign-and-package.sh --unsigned-app "$UNSIGNED_APP" --refresh-info-plist --pin-leaf-sha1 "$SHA1" --keychain "$KEYCHAIN" --dmg-name "Moda-Hub-${TAG}-macos-arm64.dmg" --write-sha256`
4. **R2-only appcast 签发与校验**：
   `MODA_INFO_PLIST=App/Info.plist MODA_R2_APP_SLUG=modahub bash _moda-infra/scripts/macos/appcast.sh --r2-only --dmg "$DMG" --tag "$TAG" --key "$KEY"`
5. **R2 原子上传与公网校验**（严格按 DMG -> `.sha256` -> `appcast.xml` -> `latest.json` 顺序上传并在每个边界校验公网 HTTP 200 与内容可读）：
   `bash _moda-infra/scripts/macos/upload-r2-release.sh --r2-only --no-overwrite-immutable --slug modahub --tag "$TAG" --dmg "$DMG" --appcast "$APPCAST"`
