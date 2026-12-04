# AGENTS.md — btScreen 开发与协作规范

本文件定义了仓库中所有 AI Agent 与开发者的强制工程协作规则，所有变更必须严格遵守。

---

## 1. 分支保护、PR 与 Release 流程（强制）

1. **禁止直推 `main` 分支**：
   - 远端 `main` 分支已启用分支保护（含管理员强制生效），禁止任何直接 `git push origin main`、禁止强推（force-push）或删除 `main`。
2. **所有改动必须走「新分支 → PR → 合并」**：
   - 无论功能开发、缺陷修复、构建脚本或文档调整，均须基于最新 `main` 新建独立分支（命名建议 `feat/<name>`、`fix/<name>`、`docs/<name>`、`chore/<name>`），推送该分支并向 `main` 创建 Pull Request。
   - 必须通过 GitHub Actions CI 检查（`macOS Swift Test & Build`、`Windows Rust Agent Test & Build`）并成功合并至 `main`。
3. **发布 Release 门禁**：
   - **仅在对应 PR 成功合并到 `main` 分支后**，才允许基于 `main` 准备或发布新版本 GitHub Release。
   - 除非用户明确指令发布 Release，日常开发与本地验证仅做本地编译安装，不自动创建或发布 Release。

---

## 2. `worktree/` 隔离开发规范（强制）

1. **项目根目录始终保持在 `main` 分支**：
   - 禁止在仓库根目录直接切换开发分支（不执行 `git checkout -b` / `git switch` 修改根目录分支），以保持根目录干净、随时可同步最新主线。
2. **在 `worktree/` 目录中为每个新需求创建独立工作树**：
   - 项目根目录下的 `worktree/` 目录已加入 `.gitignore`，不会被提交至仓库。
   - 每次开展新需求或修复任务前，先确保根目录 `main` 为最新，再于 `worktree/` 下创建新分支与工作树：
     ```bash
     mkdir -p worktree
     git worktree add -b feat/<task-slug> worktree/<task-slug> main
     ```
   - 所有文件编辑、单元测试、打包验证、commit、push 及创建 PR 操作均在 `worktree/<task-slug>` 目录内进行。
3. **合并后的清理**：
   - PR 合并至 `main` 后，可在根目录执行以下命令清理已完成的 worktree 并同步主分支：
     ```bash
     git worktree remove worktree/<task-slug>
     git branch -d feat/<task-slug>
     git pull --ff-only origin main
     ```

---

## 3. 多端目录结构与验证命令

- **macOS 宿主端（SwiftPM）**：位于 `macos/`
  - 运行单元测试：`swift test --package-path macos`
  - 构建本地 `.app`：`./scripts/build_app.sh`
  - 本地安装到 `/Applications/btScreen.app`：`./scripts/install_app.sh`
- **Windows 客户端（Rust + Slint）**：位于 `windows/`
  - 运行单元测试：`cargo test --manifest-path windows/Cargo.toml`
  - 构建 Release：`cargo build --release --manifest-path windows/Cargo.toml`
- **跨端协议规范与黄金向量**：位于 `protocol/wire_v1.md` 与 `protocol/test_vectors.json`；任何 Wire 协议变更必须同步更新两端测试并通过黄金向量校验。

---

## 4. 隐私与安全红线

- 严禁采集或上报遥测数据；严禁将按键内容或剪贴板明文写入磁盘日志。
- 严禁将个人密钥、证书、本机绝对路径或隐私信息提交到代码库与提交记录中。
