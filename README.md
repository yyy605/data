# 智能日报生成器

自动从 GitHub、飞书任务与飞书群消息中采集团队当日工作数据，生成结构化日报（Markdown + HTML），并通过邮件与飞书机器人推送。

需求与设计见 [proposal.md](./proposal.md)、[design.md](./design.md)、[task.md](./task.md)。
**模块与外部服务的接口契约见 [INTERFACES.md](./INTERFACES.md)**（函数签名、`params` 键、配置项、退出码、错误码语义）。
**技术选型与架构决策的理由见 [DECISIONS.md](./DECISIONS.md)**（28 条 ADR：为什么选 httpx / SQLite / Jinja2，为什么全同步，为什么采集失败不抛异常……）。
测试说明见 [TESTING.md](./TESTING.md)，验收结果见 [ACCEPTANCE.md](./ACCEPTANCE.md)。
需求澄清与开发过程的完整对话记录见 [PROMPTS.md](./PROMPTS.md)。

## 功能概览

- **数据采集**：GitHub Commit（含变更统计）、飞书项目任务状态变更、飞书群消息（关键词筛选）
- **日报生成**：按“代码提交 → 任务进展 → 协作沟通”三段式编排，支持 Markdown 与 HTML
- **推送通知**：SMTP 邮件 + 飞书自定义机器人 webhook
- **容错**：单数据源失败不阻断其他源，日报中标注“数据获取失败”；全部失败则不生成日报
- **定时**：每个工作日 18:00 执行，自动跳过周末与配置的节假日

## 目录结构

```
collector/   # 数据采集：github.py / lark_task.py / lark_msg.py
generator/   # 日报生成：formatter.py / template.py
notifier/    # 推送通知：email.py / lark_bot.py
shared/      # 配置、日志、异常、SQLite 存储
tests/       # 单元测试 + 端到端集成测试
scripts/     # Windows 计划任务的注册与运行脚本
main.py      # 编排入口
docker/      # 容器入口脚本（cron 调度）
```

## 环境要求

- Python 3.11+
- [uv](https://docs.astral.sh/uv/)（依赖与虚拟环境管理）

## 快速开始

```bash
uv sync
cp config.yaml.example config.yaml   # 按需修改团队成员映射、仓库、群组等
cp .env.example .env                 # 填入真实密钥
```

`config.yaml` 中的密钥均以“环境变量名”引用，真实值通过环境变量注入，不写进配置文件。

`main.py` 启动时会自动加载 `.env`（优先取 `config.yaml` 同目录，其次当前目录），已存在的环境变量优先，因此本地直接 `python main.py` 即可；容器内由 `env_file` 注入，行为一致。

### 手动触发一次日报

日报默认按计划时间自动推送，需要立即补发时手动执行一次即可，无需等待定时任务：

```bash
uv run python main.py --force              # 立即生成并推送（工作日/节假日均执行）
uv run python main.py --date 2026-11-12 --force   # 补发指定日期
```

- 不加 `--force` 时，非工作日（周末 / 法定节假日，可用 `schedule.holidays`、`schedule.workdays` 覆盖）会被跳过，退出码仍为 `0`
- 同一 `report_date` 重复执行是幂等的：数据库按日期覆盖，`reports/<日期>.md`、`reports/<日期>.html` 也会被重写，不会产生重复记录
- 只想看效果不发消息：加 `--dry-run`
- 容器内手动触发：`docker compose run --rm daily-report python main.py --force`

### 本地有 TLS 中间人代理时（Watt Toolkit / Steam++ 等）

这类工具会把 `github.com`、`api.github.com` 等域名写进 hosts 指向 `127.0.0.1`，再由本地进程做 TLS 卸载。浏览器信任其根证书，但 Python 用的是 certifi 自带信任库，于是采集报 `SSL: CERTIFICATE_VERIFY_FAILED`。

处理方式是给程序一个「certifi 信任库 + 代理根证书」的合并文件，并让 `network.ca_bundle` 指向它：

```powershell
# 1) 导出代理根证书（按证书主题匹配，按需改成自己的 CA 名称）
$cert = Get-ChildItem Cert:\LocalMachine\Root, Cert:\CurrentUser\Root |
        Where-Object { $_.Subject -match 'SteamTools' } | Select-Object -First 1
$b64 = [Convert]::ToBase64String($cert.Export('Cert'), 'InsertLineBreaks')
$caPem = "-----BEGIN CERTIFICATE-----`n$b64`n-----END CERTIFICATE-----`n"

# 2) 与 certifi 信任库合并
New-Item -ItemType Directory certs -Force | Out-Null
$certifi = uv run python -c "import certifi; print(certifi.where())"
[IO.File]::WriteAllText("certs/ca-bundle.pem",
    (Get-Content -Raw $certifi).TrimEnd() + "`n`n" + $caPem)
```

```yaml
network:
  ca_bundle: "certs/ca-bundle.pem"   # 留空则使用 certifi 默认信任库
```

`certs/` 已加入 `.gitignore`，因为证书与机器绑定。容器部署时该目录以只读方式挂载，直接复用同一份 bundle。



### 常用命令

```bash
uv run python main.py --check     # 校验配置、环境变量与各服务连通性
uv run python main.py --dry-run   # 采集并生成日报，但不推送
uv run python main.py             # 完整流程：采集 → 生成 → 存库 → 推送
uv run python main.py --date 2026-11-06 --force   # 指定日期并跳过非工作日限制
uv run pytest -q                  # 运行全部测试
```

退出码：`0` 表示成功（含跳过非工作日、dry-run），`1` 表示配置错误、全部数据源失败或推送失败。

### 环境变量

| 变量 | 说明 |
| --- | --- |
| `GITHUB_TOKEN` | GitHub 访问令牌 |
| `LARK_APP_ID` / `LARK_APP_SECRET` | 飞书应用凭据 |
| `LARK_WEBHOOK_URL` | 飞书群机器人 webhook |
| `SMTP_HOST` / `SMTP_PORT` | 邮件服务地址与端口 |
| `SMTP_USERNAME` / `SMTP_PASSWORD` | 邮件账号 |
| `SMTP_FROM` | 发件人地址 |

变量名可在 `config.yaml` 中通过 `*_env` 字段自定义。

### 数据说明

- 日报历史记录写入 SQLite（`storage.sqlite_path`，默认 `data/reports.db`）
- 同时导出人可读副本：`reports/<日期>.md` 与 `reports/<日期>.html`（目录由 `storage.reports_dir` 配置，默认 `reports`）。两者与数据库同源同次写入，同日重跑覆盖；文件写入失败不会阻断推送
- 采集窗口为**滚动 24 小时**：结束时间是执行时刻（或 `--date` 指定日期的当日 23:59:59），起点为终点前 24 小时；时区取 `team.timezone`
- 成员归属通过 `members` 中的 `github_login`、`lark_user_id`、`name`、`email`，以及可选的 `git_emails`（`git config user.email` 的原始值）与 `aliases`（英文名/曾用名等）映射；任一命中即归属，大小写不敏感
- 提交记录同时保留 `author`（GitHub 登录名，为空时退回 git 作者名）与 `author_email`：GitHub 对未绑定账号的邮箱返回 `author: null`，此时只有 git 原始身份可用于归属
- 生成条件：只要**至少一个**数据源正常返回就会生成日报；仅当三个源全部失败时才不生成并返回 `1`。采集成功但无记录不算失败，对应板块显示「今日无记录」
- 非工作日跳过：法定节假日与调休由 `chinesecalendar` 库自动识别；`schedule.holidays` / `schedule.workdays` 可手工覆盖个别日期；无需跳过时使用 `--force`
- 飞书任务采集使用 **Task v2** 接口 `/open-apis/task/v2/tasks`。该接口不支持服务端时间过滤，因此按 `updated_at` 在本地裁剪采集窗口；配置 `lark.tasklist_id` 可只采集指定任务清单（留空表示全部）

## Docker 部署

```bash
cp config.yaml.example config.yaml
cp .env.example .env        # 填入真实密钥
docker compose up -d --build
docker compose logs -f
```

容器内由 cron 按 `CRON_SCHEDULE`（默认 `0 18 * * 1-5`）与 `CRON_TZ`（默认 `Asia/Shanghai`）触发，日志输出到 Docker 标准输出，并配置了每小时一次的健康检查（等价于 `main.py --check`）。

> **注意：`config.yaml` 中的 `schedule.hour` / `schedule.minute` 目前不会被任何代码读取**，修改它们不会改变执行时间。真正生效的只有容器环境变量 `CRON_SCHEDULE`（容器部署）或宿主机 crontab / Windows 计划任务（非容器部署）。这两个键仅为后续"由配置生成调度表达式"预留，保留原样即可。

容器默认使用 `DOCKER_DNS`（缺省 `223.5.5.5`）解析域名。原因是 WSL 通过 Windows DNS 代理会继承 Windows 的 hosts 覆盖，若本机装了 hosts 型代理（如 Watt Toolkit 把 `api.github.com` 指向 `127.0.0.1`），容器内该地址指向容器自身，采集会直接 `Connection refused`。指定外部解析器可绕开这一层；需要走企业内网 DNS 时用 `DOCKER_DNS=<你的 DNS>` 覆盖。

如需单次执行而非调度：

```bash
docker compose run --rm daily-report .venv/bin/python main.py --dry-run
```

## 定时调度

日报必须由外部触发器驱动——程序本身是"跑一次就退出"的批处理，不会常驻。三种方式任选其一。

### 方式一：Windows 计划任务（Windows 主机推荐）

WSL 虚拟机空闲会被 Windows 回收，回收后容器随之停止；Windows 重启后也没有任何东西会自动启动 WSL。因此在这类机器上，让计划任务直接跑原生 Python 更可靠：

```powershell
# 注册（只需一次，18:00 可改）
powershell -ExecutionPolicy Bypass -File .\scripts\register-scheduled-task.ps1

# 查看状态与下次运行时间
Get-ScheduledTask -TaskName SmartDailyReport | Select-Object TaskName, State
Get-ScheduledTaskInfo -TaskName SmartDailyReport

# 立即手动触发一次任务（等价于到点）
Start-ScheduledTask -TaskName SmartDailyReport

# 移除
Unregister-ScheduledTask -TaskName SmartDailyReport -Confirm:$false
```

注册后的行为：

| 设置 | 值 | 意义 |
| --- | --- | --- |
| 触发 | 每天 18:00 | 是否真正生成由 `main.py` 判断（周末/节假日跳过），节假日逻辑只有一处 |
| `StartWhenAvailable` | 开启 | 关机或休眠错过时间后，开机即补跑一次 |
| 电池策略 | 允许启动、不因切换电池而停止 | 笔记本默认策略会拒绝在电池供电时启动，必须放宽 |
| `WakeToRun` | 关闭 | 不唤醒休眠中的电脑，只在电脑醒着时发 |
| 运行身份 | 当前用户、仅在登录时 | 无需保存密码；锁屏仍可运行 |

输出全部写入 `logs/scheduled-run.log`（超过 5MB 自动轮转为 `.1`），因为计划任务会丢弃 stdout。排查"为什么没发"时先看这个文件末尾的 `exit=`。

### 方式二：Docker 容器（需保证 WSL/Docker 常驻）

```bash
docker compose up -d
```

容器内由 `docker/entrypoint.sh` 写一条 crontab，按 `CRON_SCHEDULE`（默认 `0 18 * * 1-5`）与 `CRON_TZ`（默认 `Asia/Shanghai`）触发。注意这条路径依赖 WSL 与 `dockerd` 持续运行；若机器会重启，需要另外安排开机拉起 WSL 的动作。

### 方式三：宿主 cron（Linux 服务器）

```cron
0 18 * * 1-5 cd /opt/smart-daily-report && .venv/bin/python main.py >> logs/daily-report.log 2>&1
```

### 验证调度是否真的在工作

```powershell
# 上次运行结果：0 为成功
Get-ScheduledTaskInfo -TaskName SmartDailyReport | Select-Object LastRunTime, LastTaskResult, NextRunTime
# 本次运行的完整输出
Get-Content logs\scheduled-run.log -Tail 20
```

### 推送失败排查

日志里 `push_email` / `push_lark_bot` 的布尔值直接说明各通道成败。常见的飞书失败：

| 日志中的错误 | 原因 | 处理 |
| --- | --- | --- |
| `19024 Key Words Not Found` | 机器人开了「自定义关键词」，消息正文不含该词 | 把该词填进 `lark.bot_keyword`，或把机器人关键词改成「日报」（标题正文天然包含） |
| `19021 sign match fail` | 机器人启用了签名校验 | 关闭签名校验，或按其规则实现签名 |
| `230002 Bot/User can NOT be out of the chat` | 机器人不在群里 | 把应用添加为群机器人 |
| `Connection refused` | 本机 hosts 被代理改写 | 见上文 `network.ca_bundle` 与 `DOCKER_DNS` |

退出码 `1` 表示至少一个通道失败——即使另一个成功。这是刻意的：推送失败不应被当成成功。

### Windows + WSL2 部署

Windows 上通过 WSL2 运行 Docker Engine（无需 Docker Desktop）：

```powershell
# 1. 启用 WSL2 功能（管理员），然后重启
dism /online /enable-feature /featurename:Microsoft-Windows-Subsystem-Linux /all /norestart
dism /online /enable-feature /featurename:VirtualMachinePlatform /all /norestart

# 2. 安装 Ubuntu（离线镜像亦可：wsl --install --from-file xxx.wsl --name Ubuntu-24.04）
wsl --install -d Ubuntu
```

在 Ubuntu 内安装 Docker Engine 并启用 systemd：

```bash
# 换用清华源（国内网络）
sudo sed -i 's#http://archive.ubuntu.com/ubuntu#https://mirrors.tuna.tsinghua.edu.cn/ubuntu#g' /etc/apt/sources.list.d/ubuntu.sources
sudo apt-get update

sudo apt-get install -y ca-certificates curl gnupg
sudo install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://mirrors.tuna.tsinghua.edu.cn/docker-ce/linux/ubuntu/gpg \
  | sudo tee /etc/apt/keyrings/docker.asc > /dev/null
sudo chmod a+r /etc/apt/keyrings/docker.asc
echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] \
https://mirrors.tuna.tsinghua.edu.cn/docker-ce/linux/ubuntu noble stable" \
  | sudo tee /etc/apt/sources.list.d/docker.list
sudo apt-get update
sudo apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
sudo usermod -aG docker $USER

# 启用 systemd（否则 systemctl 不可用）
printf '\n[boot]\nsystemd=true\n' | sudo tee -a /etc/wsl.conf
```

回到 Windows 执行 `wsl --shutdown`，重新进入 Ubuntu 后：

```bash
sudo systemctl enable --now docker
docker run --rm hello-world
```

WSL2 内建议把项目放在 `~/` 而非 `/mnt/d/`（跨文件系统构建明显更慢）：

```bash
cp -r "/mnt/d/Smart Daily Report Generator" ~/smart-daily-report
cd ~/smart-daily-report && docker compose up -d --build
```

若 `docker pull` 访问 Docker Hub 失败，配置国内镜像加速器 `/etc/docker/daemon.json`：

```json
{
  "registry-mirrors": [
    "https://docker.m.daocloud.io",
    "https://docker.1ms.run",
    "https://hub.rat.dev"
  ]
}
```

然后 `sudo systemctl restart docker`。

### 容器内常用命令

```bash
# 单次执行（不推送）
docker compose run --rm daily-report python main.py --dry-run

# 校验配置与连通性
docker compose run --rm daily-report python main.py --check

# 立即生成一次（跳过非工作日限制）
docker compose run --rm daily-report python main.py --force
```

## 非功能约束

- **日志**：JSON Lines 格式，包含开始/结束时间、各数据源条数、推送结果
- **安全**：密钥仅通过环境变量注入；飞书消息过滤敏感关键词（薪资、绩效等）
- **降级**：单个数据源超时或失败不影响其他数据源，日报显式标注失败来源
