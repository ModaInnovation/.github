# ModaInnovation/.github

Moda Innovation 原生 macOS 应用（`modaBar`、`modaShot`、`modaTile`、`modaPaste`）的组织级共享 GitHub Actions Reusable Workflows 与参数化构建、签名、Sparkle 更新清单、发布及公开下载校验基建。

## 目录结构

```text
.github/workflows/
  macos-ci.yml                   # CI：并行测试与编译、临时签名打包与发布演练、上传 main 产物
  macos-release.yml              # Release：标签祖先校验、复用产物、正式签名校验、构建发布
  macos-verify-distribution.yml  # 分发校验：校验 Sparkle appcast.xml、DMG 与官网直链下载
scripts/macos/
  lib.sh                         # 从 Resources/Info.plist 与环境变量加载应用配置
  resolve-env.sh                 # 向 GITHUB_ENV 写入统一应用变量
  sparkle.sh                     # 单一真源：集中锁定 Sparkle 2.11.0 及 SHA-256 校验和
  compile.sh                     # Apple Silicon Release 编译
  setup-signing.sh               # 创建本地 / CI 临时自签名钥匙串与身份
  prepare-signing.sh             # CI 正式发布密钥还原与证书 SHA-256 指纹锁定
  runner-signing.sh              # 在 GitHub-hosted macOS runner 配置临时代码签名信任
  build.sh                       # 组装 .app / 图标 / 资源 / 扩展钩子 / Sparkle / 代码签名 / DMG
  ci-prepare.sh                  # 安全校验并复用 main 构建产物，或并行测试与编译
  release-version.sh             # 标签校验、旧 appcast 验签、Sparkle 构建号防倒退
  appcast.sh                     # 挂载 DMG 校验、Ed25519 公私钥配对校验、生成并签发 appcast.xml 与 appcast-r2.xml
  publish.sh                     # Draft 发布、资产上传与 SHA-256 核对、转正 Latest
  upload-r2-release.sh           # 按统一 R2 契约原子同步 DMG、.sha256、appcast.xml 与 latest.json
  update-product-index.sh        # 读取/验签 R2 hub/product-index.json，合并版本并 Ed25519 重签写回（含 412 重试与回读验签）
  product-index-tool.swift       # 原生 Swift + CryptoKit 辅助工具（与 ModaKit 字节级兼容）
  test-release.sh                # 发布演练：Info.plist / .strings 语法检查 / 签名 / 负面用例 / 构建号防倒退
  verify-distribution.sh         # 公开下载验包（Sparkle 更新源 + DMG + 可选官网直链，兼容 GitHub 与 R2）
  local-release.sh               # 本机签名发布模式一键串联脚本
```

## 快速接入示例（Caller Workflow）

建议生产环境将 `@<commit-sha>` 与 `infra_ref: <commit-sha>` 固定到同一提交 SHA，避免上游漂移。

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
      extra_resources: 'Outfit.ttf Outfit-OFL.txt'
      infra_ref: <commit-sha>

  release:
    if: github.event_name == 'push' && github.ref_type == 'tag' && github.repository == 'ModaInnovation/modapaste' && vars.MODAPASTE_LOCAL_SIGNING != 'true'
    permissions:
      contents: write
      actions: read
    uses: ModaInnovation/.github/.github/workflows/macos-release.yml@<commit-sha>
    with:
      extra_resources: 'Outfit.ttf Outfit-OFL.txt'
      keychain_base64_secret: MODAPASTE_KEYCHAIN_BASE64
      keychain_password_secret: MODAPASTE_KEYCHAIN_PASSWORD
      signing_cert_sha256_secret: MODAPASTE_SIGNING_CERT_SHA256
      infra_ref: <commit-sha>
    secrets: inherit

  verify-downloads:
    needs: release
    if: ${{ !cancelled() && (needs.release.result == 'success' || github.event_name == 'release') }}
    permissions:
      contents: read
    uses: ModaInnovation/.github/.github/workflows/macos-verify-distribution.yml@<commit-sha>
    with:
      extra_download_urls: 'https://modainnovation.com/modapaste/download'
      infra_ref: <commit-sha>
```

## 四仓差异兼容与扩展钩子

应用元数据（`CFBundleName`、`CFBundleIdentifier`、`LSMinimumSystemVersion`、`SUFeedURL`）均直接从调用方仓库的 `Resources/Info.plist` 读取，只需按需传入差异项：

| 仓库 | `extra_resources` | `test_command` | `post_bundle_script` | `extra_download_urls` |
| :--- | :--- | :--- | :--- | :--- |
| `modapaste` | `Outfit.ttf Outfit-OFL.txt` | 默认 `bash Tests/run.sh` | 无 | `https://modainnovation.com/modapaste/download` |
| `modabar` | `modaBarMark.png Outfit.ttf Outfit-OFL.txt Coast.jpg` | 默认 `bash Tests/run.sh` | 无 | `https://modainnovation.com/modabar/download` |
| `modatile` | `Outfit.ttf Outfit-OFL.txt Coast.jpg` | 默认 `bash Tests/run.sh` | 无 | 可按需配置 |
| `modashot` | `Lago.jpg Outfit.ttf Outfit-OFL.txt Sounds` | `bash Tests/run.sh --ci` | `Scripts/intents.sh`（接收绝对路径 `app work sparkle`） | 可按需配置 |

说明：
- `Resources/*.lproj` 会在打包时自动复制，且 `test-release.sh` 会对其中所有 `*.strings` 自动执行 `plutil -lint -s` 和逐字节比对。
- 仓库若保留本地薄封装 `./build.sh` 与 `./setup-signing.sh`，CI 演练和正式发布会自动通过薄封装调用共享脚本，顺带覆盖验证本地入口。

## Secrets 零迁移映射机制

`macos-release.yml` 同时支持两种密钥传递方式，既有 GitHub Environment（`macos-release`）中的前缀 Secret 无需重命名：

1. **GitHub Environment Secrets（推荐，适配现有四仓）**：
   GitHub Actions 不允许调用方 job 直接声明 `environment:`，因此无法在 caller 的 `secrets:` 块中直接读取 Environment Secret。调用方使用 `secrets: inherit`，并通过 `*_secret` 输入指定现有前缀名（如 `keychain_base64_secret: MODABAR_KEYCHAIN_BASE64`），`macos-release.yml` 在绑定 `environment: macos-release` 后按名称读取。
2. **Repository / Organization Secrets 显式映射**：
   若密钥存放在仓库或组织级 Secrets，也可在 caller 直接显式映射统一语义名称：`KEYCHAIN_BASE64`、`KEYCHAIN_PASSWORD`、`SPARKLE_PRIVATE_KEY`、`SIGNING_CERT_SHA256`。

### 证书 SHA-256 指纹校验策略
- `require_signing_cert_sha256` 默认 `true`（默认安全开启）。
- 可通过 Secret（`SIGNING_CERT_SHA256` / `<PREFIX>_SIGNING_CERT_SHA256`）或非机密输入 `signing_cert_sha256` 传入（支持带冒号或纯 64 位十六进制）。
- 仅在存量仓库尚未录入指纹的过渡期，可显式设置 `require_signing_cert_sha256: false`。

## Inputs 与 Secrets 参考

### `macos-ci.yml` Inputs
- `infra_ref`（**必填**）：本仓库共享脚本检出引用，必须与 `uses:` 中的 `@<commit-sha>` 保持一致，防止漂移。
- `app_name`：可选，默认读取 `Info.plist` 的 `CFBundleName`。
- `test_command`：测试入口命令，默认 `bash Tests/run.sh`。
- `extra_resources`：附加资源路径列表（相对 `Resources/`）。
- `post_bundle_script`：打包后、签名前钩子脚本。
- `expected_feed_url`：可选，覆盖默认 `SUFeedURL` 校验地址（适配自定义更新源域名）。
- `workflow_file`：调用方工作流文件名，默认 `macos.yml`。
- `reuse_on_dispatch`：手动触发时是否复用 `main` 产物，默认 `true`。
- `runs_on` / `developer_dir`：Runner 与 Xcode 路径配置。

### `macos-release.yml` Inputs & Secrets
- `infra_ref`（**必填**）：与 `uses:` 中的 `@<commit-sha>` 保持一致。
- 继承上述构建参数，另提供：`release_environment`（默认 `macos-release`）、`keychain_base64_secret`、`keychain_password_secret`、`sparkle_private_key_secret`、`signing_cert_sha256_secret`、`signing_cert_sha256`、`require_signing_cert_sha256`（默认 `true`）、`release_notes`。
- Cloudflare R2 同步输入：`r2_bucket`（默认 `moda-releases`）、`r2_public_base_url`（默认 `https://dl.modainnovation.com`）、`r2_app_slug`（默认仓库名小写）、`r2_account_id_secret`（默认 `CLOUDFLARE_ACCOUNT_ID`）、`r2_api_token_secret`（默认 `CLOUDFLARE_R2_API_TOKEN`，兼容回退 `CLOUDFLARE_API_TOKEN`）、`require_r2_upload`（默认 `false`，未配置凭据时输出 warning 并跳过）。
- Moda Hub 产品索引重签输入：`product_id`（留空跳过）、`product_display_name`、`product_summary`、`product_website_url`、`product_release_channel`（留空保留旧值，新产品默认 `stable`）、`product_index_r2_key`（默认 `hub/product-index.json`）、`product_index_key_id`（默认 `moda-hub-v1`）、`product_index_fallback_url`（默认 `https://modainnovation.com/.well-known/moda/product-index.json`）、`product_index_signing_key_secret`（默认 `MODA_PRODUCT_INDEX_SIGNING_KEY`）、`require_product_index_update`（默认 `false`，缺配置或私钥时输出 warning 并跳过）。
- 可选显式 Secrets：`KEYCHAIN_BASE64`、`KEYCHAIN_PASSWORD`、`SPARKLE_PRIVATE_KEY`、`SIGNING_CERT_SHA256`、`CLOUDFLARE_ACCOUNT_ID`、`CLOUDFLARE_R2_API_TOKEN`、`CLOUDFLARE_API_TOKEN`、`MODA_PRODUCT_INDEX_SIGNING_KEY`（同名查找优先取 `*_secret` 指定前缀名）。

### `macos-verify-distribution.yml` Inputs
- `infra_ref`（**必填**）：与 `uses:` 中的 `@<commit-sha>` 保持一致。
- `tag`：待验证标签（留空自动取 `release.tag_name` 或 `github.ref_name`）。
- `app_name`：可选应用名。
- `extra_download_urls`：可选官网直链下载 URL 列表（支持 302 跳转至 `dl.modainnovation.com` 或 GitHub Releases）。
- `r2_public_base_url` / `r2_app_slug`：可选 R2 公网基址与 slug 覆盖。
- `runs_on`。
