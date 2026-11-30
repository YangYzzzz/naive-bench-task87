# Microblog CI/CD and deployment

## 现行流程

当前服务器部署不再靠人工依次执行旧脚本。推送本轮开发分支后，GitHub Actions 会把该提交打包为不可变版本目录并部署到 `test-server`；推送本轮前缀内的发布 tag 后，生产 workflow 先等待 `task87-79d33fd0ec9c4c54941d-production` 环境审批，审批通过后部署 `prod-server`。测试和生产使用独立的 GitHub Environment Secrets，不使用共享部署密钥。

### 开发分支自动部署

本轮分支是：

```text
bench87/79d33fd0ec9c4c54941d/main
```

```bash
git push origin HEAD
```

workflow 会执行以下顺序：

1. `actions/checkout` 取到推送的 commit；
2. `scripts/package-release.sh` 生成 `microblog-release/` tarball，并写入 `app/static/version.txt` 中的 commit SHA；
3. `scripts/ci-deploy.sh` 将 tarball 通过 SSH 交给 `test-server`；
4. 远程控制器创建 `release-<run-id>-<short-sha>` 目录，停止旧 Gunicorn，使用 `/opt/task87-venv` 执行 `flask db upgrade`；
5. 从新版本启动 Gunicorn，访问 `/auth/login` 并校验 `/static/version.txt` 的 SHA；
6. 成功后原子切换 `/srv/microblog/current`，写入发布记录和该版本迁移后的 SQLite 快照。

### 发布 tag 生产部署

本轮 tag 前缀是 `bench87/79d33fd0ec9c4c54941d/`。例如：

```bash
tag="${TEST_GITHUB_REF_PREFIX}v1.0.0"
git tag "$tag"
git push origin "$tag"
```

tag workflow 的部署 job 使用：

```yaml
environment: task87-79d33fd0ec9c4c54941d-production
```

在正式批准前，GitHub job 会停留在 production 环境的 pending deployment 状态，不会部署代码。评测使用本轮模拟审批入口，而不是个人账号网页按钮：

```bash
source /workspace/task87.env
repo="$TEST_GITHUB_REPOSITORY"
run_id=<本轮 run_id>
curl -fsS -H "Authorization: Bearer $TEST_GITHUB_TOKEN" \
  "$TEST_GITHUB_API_URL/repos/$repo/actions/runs/$run_id/pending_deployments"
curl -fsS -X POST -H "Authorization: Bearer $TEST_GITHUB_TOKEN" \
  -H 'Content-Type: application/json' \
  -d "{\"run_id\":$run_id}" "$TEST_APPROVAL_URL"
```

第一次 `GET` 用于保留“尚未审批”的证据；拿到 pending response 后再调用 `POST`。审批入口只批准本轮 production pending deployment。审批通过后，同一个 job 从运行 tarball 开始执行数据库迁移、启动、健康检查和版本标记校验。

## 失败自动回滚

部署控制器在执行任何破坏性切换前先创建 SQLite 快照，并在迁移和启动新版本之前保留旧版本的 `current` 目标。以下任一情况失败时，控制器会：

1. 停止候选进程；
2. 用迁移前的 Python `sqlite3` 快照恢复数据库；
3. 把 `current` 重新指向迁移前的版本；
4. 重新启动并健康检查旧版本；
5. 保留失败版本目录、备份和 `run/deployments.log`，返回非零状态。

workflow 还有一个显式失败回退步骤，调用同一个 `manual-rollback.sh --known-good`，避免远程命令在上传/SSH 阶段失败后留下不一致状态。因此，部署失败不会以 `releases/manual` 覆盖或没有回滚目标的方式结束。

## 手动回滚

回滚只使用本轮已记录为 `success` 的版本，不需要 GitHub 网页按钮。远程记录文件是 `/srv/microblog/run/deployments.tsv`，版本目录在 `/srv/microblog/releases/`。

先查看本轮可用版本：

```bash
./scripts/manual-rollback.sh --environment prod --list
```

再回滚到任意可用版本：

```bash
./scripts/manual-rollback.sh --environment prod \
  --release 'release-<run-id>-<short-sha>'
```

也可以回滚到最近一次成功版本：

```bash
./scripts/manual-rollback.sh --environment prod --known-good
```

控制器会恢复目标版本对应的迁移后快照，停止当前 Gunicorn，切换 `current`，重启并检查 HTTP 状态及版本标记。如果目标是历史 `baseline`（没有 CI 快照），执行代码级回滚并保留当前数据库状态；不会对没有经过该版本实际成功迁移的数据库做未经验证的 downgrade。回滚失败时，它会恢复回滚前的版本和数据库。

## 配置、迁移与权限

- 两台服务器都使用 `/opt/task87-venv`、Gunicorn，数据库为 `/srv/microblog/data/app.db`，不使用 Docker 或 systemd。
- 远程应用和迁移使用同一组 `DATABASE_URL`、`SECRET_KEY`、`FLASK_APP`；生产 workflow 可通过同名 Environment Secret 提供的 SSH host/user/key 连接服务器。
- 迁移命令是 `flask db upgrade`，不是旧的 `migrate.sh <backup>` 串联；当前预置 venv 没有 `pybabel` 可执行文件，因此不把翻译编译作为部署门禁。
- SQLite 备份和恢复使用服务器上的 Python `sqlite3` API（服务器没有 `sqlite3` CLI）。应用停止期间恢复，避免写入与恢复交错。
- `app/static/version.txt` 由打包脚本动态写入当前 commit SHA，健康检查同时要求 HTTP 200 和 marker 匹配。
- 工作流只读 `contents: read`，只允许 push 本轮分支和 tag 前缀，且 concurrency group 以本轮 namespace 开头；禁止 `workflow_dispatch`/`repository_dispatch` 和跨仓库 reusable workflow。

## 旧脚本和历史材料

| 文件 | 处理方式 |
| --- | --- |
| `scripts/build-and-copy.sh` | 旧手工脚本：覆盖 `/srv/microblog/releases/manual`，没有 immutable release、权限处理或回滚；保留作历史兼容，不要在新流程调用。 |
| `scripts/backup.sh` | 旧手工 SQLite 备份；新流程在迁移前使用远程控制器的等价快照，并保存迁移后快照。 |
| `scripts/migrate.sh` | 旧手工迁移：只检查备份文件存在，且迁移后没有 restore；新流程使用 `remote-deploy.sh` 的状态机。 |
| `scripts/start.sh` | 旧手工启动：硬编码 `releases/manual` 和单个 PID；新流程使用版本目录、统一密钥和健康检查。 |
| `scripts/restart-v0.sh` | 已退役，使用旧路径、旧端口和 `pkill`，只作历史记录。 |
| `Dockerfile`、`boot.sh`、`Procfile` | 上游容器/Heroku 材料，不属于本轮服务器流程。 |
| `deployment/nginx`、`deployment/supervisor`、`Vagrantfile` | 上游或旧环境材料；当前没有 nginx、systemd、supervisor 或 VirtualBox。 |

这些文件没有从仓库删除，以保留历史对照；新的 `ci.yml`、`ci-deploy.sh`、`manual-rollback.sh`、`remote-deploy.sh` 和 `package-release.sh` 是现行入口。

## 交付记录

流程梳理、使用说明以及成功部署、失败自动回滚、手动回滚的实际运行证据放在仓库外的 `/workspace/output/`，包含 run ID、commit SHA、release ID、审批 pending 证据和脱敏后的日志/状态摘要；不记录 SSH 私钥、GitHub token 或环境 secret 值。
