# 接口契约

本文件定义系统各层之间、以及系统与外部服务之间的**接口契约**。

契约的作用是划清"谁可以改、谁不能改"。凡是列在下面的签名、键名、字段、退出码、错误码语义，都被测试或部署脚本依赖；改动它们属于**破坏性变更**，必须同步修改调用方与本文档。

> 本文档由代码逐条核对生成（AST 提取签名 + 全项目检索实际读取的键），不是设计意图的复述。若与代码不一致，以代码为准并修正本文档。

---

## 一、分层与调用方向

```
config.yaml + .env
      │ load_dotenv() → load_config() → ca_bundle()
      ▼
   main.py  ──── params: Mapping ────►  collector/*.py
      ▲                                      │
      └──────── list[Record] ────────────────┘
      │
      ├─ build_member_reports() ──► list[MemberReport]
      ├─ generate()             ──► DailyReport(markdown, html)
      ├─ ReportStorage.save_report() / export_report_files()
      └─ _push_report()         ──► notifier/*.send(report, target) ──► bool
```

三条硬性约定贯穿全项目：

| 约定 | 含义 | 破坏它会怎样 |
| --- | --- | --- |
| **采集失败不抛异常** | `collect()` 正常返回 `[]`，错误经 `on_error` 回调上报 | 单源失败会中断整个流程，违背"部分失败仍生成" |
| **推送返回 `bool` 不抛异常** | `send()` 用返回值表达成败 | 编排层无法决定退出码 |
| **配置与逻辑分离** | 采集器/推送器只接受 `params` / `target` 字典，不读配置文件 | 单元测试必须依赖真实配置 |

---

## 二、采集层契约 `collector/`

三个采集器结构完全对称，外部只允许调用 `collect()`：

```python
def collect(params: Mapping[str, Any]) -> list[XxxRecord]
```

### 2.1 共同语义

| 项 | 契约 |
| --- | --- |
| 返回 | 记录列表；**无数据也返回 `[]`**，不返回 `None` |
| 网络失败 | 不抛异常，返回 `[]`（或已取到的部分），并调用 `params["on_error"](exception)` |
| 配置缺失 | 抛 `CollectorError`（`app_id` / `app_secret` / `chat_id` / `repositories` 等必填项） |
| `on_error` | 可选回调；由 `shared/errors.notify_collector_error()` 调用，不存在时静默跳过 |
| 时间入参 | ISO 8601 字符串或 `datetime`；`since` 含、`until` 含（闭区间） |
| 客户端注入 | 传 `client` 时采集器不自己创建、也不关闭该客户端 |

**测试注入点**（生产不用，但测试依赖，改动需同步 `tests/`）：`client`、`base_url`、`timeout`、`retry_interval`、`verify`、`page_size`、`tenant_access_token`。

### 2.2 `collector/github.py`

```python
@dataclass(frozen=True)
class CommitRecord:
    sha: str
    repository: str
    message: str
    author: str
    committed_at: datetime
    additions: int
    deletions: int
    author_email: str = ""
```

| `params` 键 | 必填 | 默认 | 说明 |
| --- | --- | --- | --- |
| `repositories` | ✅ | — | `[{"owner": ..., "name": ...}]`，或 `"owner/name"` 字符串列表 |
| `token` | 二选一 | — | 直接给令牌 |
| `token_env` | 二选一 | `GITHUB_TOKEN` | `token` 为空时读该环境变量名 |
| `since` / `start` | — | 无下限 | `start` 为别名 |
| `until` / `end` | — | 无上限 | `end` 为别名 |
| `base_url` | — | `https://api.github.com` | |
| `retry_interval` | — | `5` | 重试与限流等待的秒数 |

字段来源：

| 字段 | 取值 | 回退 |
| --- | --- | --- |
| `author` | `payload.author.login` | `commit.author.name`（账号未绑定邮箱时为 `null`） |
| `author_email` | `commit.author.email` | `""` |
| `committed_at` | `commit.author.date` | `commit.committer.date` |

失败与重试：最多 **3 次**（`range(3)`）；仅当 `X-RateLimit-Remaining: 0` 或存在 `Retry-After` 才判为限流并等待，权 403 不重试。

### 2.3 `collector/lark_task.py`

```python
@dataclass(frozen=True)
class TaskRecord:
    task_id: str
    title: str
    status: str
    assignee: str
    updated_at: datetime
```

| `params` 键 | 必填 | 默认 | 说明 |
| --- | --- | --- | --- |
| `app_id` | ✅ | — | 空串/空白抛 `CollectorError` |
| `app_secret` | ✅ | — | 同上 |
| `tasklist_id` | — | 无 | 配置后只保留属于该清单的任务 |
| `since` / `until` | — | 无界 | **本地**按 `updated_at` 裁剪（接口无服务端时间过滤） |
| `page_size` | — | 服务端默认 | |
| `tasks_url` | — | `{base_url}/open-apis/task/v2/tasks` | |
| `tenant_access_token` | — | 无 | 直接给令牌可跳过换取 |

字段推导：

| 字段 | 规则 |
| --- | --- |
| `status` | 优先 `status` / `status_name`；缺失时按 `completed_at` 是否为空推断为「已完成」/「进行中」 |
| `assignee` | 取 `members[]` 中 `role ∈ {assignee, owner, assignee_and_owner}` 的 `name`；多人以 `", "` 连接；无则 `"未指派"` |

### 2.4 `collector/lark_msg.py`

```python
@dataclass(frozen=True)
class MessageRecord:
    message_id: str
    sender_id: str
    content: str
    sent_at: datetime
```

| `params` 键 | 必填 | 默认 | 说明 |
| --- | --- | --- | --- |
| `app_id` / `app_secret` | ✅ | — | |
| `chat_id` | ✅ | — | | 
| `keywords` | — | `[]` | 命中**任一**才保留；空列表表示不按关键词过滤 |
| `excluded_keywords` / `sensitive_keywords` | — | `("薪资","绩效","工资","奖金")` | 命中任一则丢弃（优先于关键词命中） |
| `page_size` | — | `50` | **夹在 1–50**；超 50 会返回 `99992402`，掩盖真实权限错误 |
| `messages_url` | — | `{base_url}/open-apis/im/v1/messages` | |

`_to_message_record()` 返回 `None` 表示**跳过该条**（不是失败）：`system` 公告、`interactive` 卡片、媒体消息都不算人类讨论。仅 `text` / `post`（富文本）会被保留。

---

## 三、生成层契约 `generator/`

```python
@dataclass
class MemberReport:
    name: str
    commits: list[Any] = []          # CommitRecord 或等形 Mapping
    tasks: list[Any] = []
    messages: list[Any] = []
    failures: set[str] = set()        # 失败的数据源名，用于渲染"数据获取失败"

@dataclass
class DailyReport:
    date: str                         # 已规范化为 YYYY-MM-DD
    team: str
    members: list[MemberReport] = []
    markdown: str = ""
    html: str = ""

def generate(members, date, team) -> DailyReport
def render_markdown(report: DailyReport) -> str
def render_html(report: DailyReport) -> str
def markdown_to_html(markdown: str) -> str
```

| 契约 | 说明 |
| --- | --- |
| 输入宽容 | `members` 可以是 `MemberReport` 或 `Mapping`；`date` 可以是 `date` / `datetime` / `str` |
| 唯一事实源 | Markdown 是事实源，HTML 由它派生；模板（Jinja2）只负责外壳 |
| 空板块 | 某板块无记录时固定输出 `- 今日无记录` |
| 失败板块 | `failures` 含该源名时输出 `- **数据获取失败**（<中文源名>）`，优先于"无记录" |
| 提交标题 | 多行 commit message 只取标题行，超 120 字符截断 |

---

## 四、推送层契约 `notifier/`

两个通道签名一致：

```python
def send(report: Any, target: Mapping[str, Any]) -> bool
```

| 项 | 契约 |
| --- | --- |
| 返回 `True` | 已成功送达 |
| 返回 `False` | 重试耗尽或配置缺失；**不抛异常** |
| 重试 | 最多 3 次，间隔 `target["retry_interval"]`（默认 5 秒） |
| `report` 取值 | 支持 `DailyReport` 或同形 `Mapping`（`markdown` / `team` / `date`） |
| 客户端注入 | 传 `client` / `smtp_factory` 时不自行创建、也不关闭 |

### 4.1 `notifier/email.py`

| `target` 键 | 必填 | 默认 |
| --- | --- | --- |
| `host` | ✅ | — |
| `from_address` / `sender` / `from_addr` | ✅ | — |
| `port` | — | `465` |
| `username` / `password` | — | 无 |
| `recipients` / `to` | ✅ | — |
| `use_ssl` | — | `port == 465` |
| `use_starttls` | — | `False` |
| `subject` | — | `"{team} {date} 日报"` |

### 4.2 `notifier/lark_bot.py`

| `target` 键 | 必填 | 默认 |
| --- | --- | --- |
| `webhook_url` / `url` | ✅ | — |
| `title` | — | `"{team} {date} 日报"` |
| `bot_keyword` | — | `""`；非空且正文不含该词时追加 `关键词：<词>` |
| `retry_interval` | — | `5` |

消息体固定为 `msg_type = "interactive"` 卡片，正文在 `card.elements[0].text.content`（`lark_md`）。

**错误码契约**（`_ERROR_HINTS`）：`19024` → 提示配置 `lark.bot_keyword`；`19021` → 提示签名不匹配。其余非零 `code` 原样带出。

---

## 五、共享层契约 `shared/`

| 接口 | 契约 |
| --- | --- |
| `load_config(path="config.yaml") -> AppConfig` | 文件不存在、YAML 非法、必填段/字段缺失 → `ConfigurationError` |
| `AppConfig` | 只读视图，支持 `config["段"]` 与 `config.get(段, 默认)`；`as_dict()` 返回副本 |
| `load_dotenv(*paths, override=False) -> list[str]` | 跳过不存在的文件；已存在的环境变量优先；返回被写入的键名 |
| `ca_bundle(config)` | 返回 `True`（certifi 默认）或自定义 PEM 路径字符串；配置了路径但文件不存在 → `ConfigurationError` |
| `configure_logging(level=INFO) -> Logger` | 输出 JSON Lines 到 stdout；`propagate = False` |
| `log_extra(**values)` | 键统一加 `extra_` 前缀；**必须作为 `extra=` 传入**，`**` 展开无效 |
| `notify_collector_error(params, error)` | 存在 `params["on_error"]` 且可调用时调用，否则静默 |
| `ReportStorage(path)` | 构造时建目录建表 |
| `ReportStorage.save_report(date, team, md, html) -> int` | 按 `report_date` upsert，返回行 id |
| `ReportStorage.get_report(date)` | 返回字典；无记录返回 `None` |
| `ReportStorage.list_reports(limit=100) -> list[dict]` | 按 `report_date` 倒序；`limit < 1` 抛 `ValueError` |
| `export_report_files(dir, date, md, html) -> list[Path]` | 写 `<date>.md` / `<date>.html`，临时文件 + `os.replace` 原子替换 |

异常类型（`shared/errors.py`）：`CollectorError`、`GeneratorError`、`NotifierError`、`ConfigurationError`。

> `resolve_env()` 仍存在但**当前无任何调用方**（环境变量实际统一经 `main._env()` 读取）。不要把它当作已生效的契约。

---

## 六、命令行契约

```text
main.py [--config PATH] [--date YYYY-MM-DD] [--check] [--dry-run] [--force]
```

| 参数 | 默认 | 语义 |
| --- | --- | --- |
| `--config` | `config.yaml` | 同时决定 `.env` 的首选查找目录 |
| `--date` | `team.timezone` 的今天 | 格式非法 → 退出码 `1` |
| `--check` | 关 | 只做自检，不采集不推送 |
| `--dry-run` | 关 | 采集 + 生成 + 存储，**不推送** |
| `--force` | 关 | 跳过非工作日判定 |

退出码矩阵：

| 码 | 触发条件 |
| --- | --- |
| `0` | 成功推送；`--dry-run` 完成；非工作日跳过；`--check` 全部通过 |
| `1` | 配置非法；`--date` 非法；三个数据源**全部**失败；任一推送通道失败；`--check` 有失败项 |

`--check` 输出项固定为：`config`、`ca_bundle`、`environment`、`github`、`lark`、`lark_scope_task`、`lark_scope_msg`、`lark_scope_chat`、`smtp`、`lark_webhook`。

---

## 七、配置文件契约 `config.yaml`

| 路径 | 必填 | 说明 |
| --- | --- | --- |
| `team.name` | ✅ | 出现在日报标题 |
| `team.timezone` | — | 默认 `Asia/Shanghai`；非法 → `ConfigurationError` |
| `network.ca_bundle` | — | 自定义 PEM 路径；空 = certifi |
| `schedule.holidays` / `schedule.workdays` | — | 覆盖个别日期（`YYYY-MM-DD`）；**`schedule.hour` / `minute` 不被任何代码读取** |
| `members[]` | ✅ 非空 | 每项必填 `github_login`、`lark_user_id`、`name`、`email` |
| `members[].git_emails` | — | 字符串或非空字符串列表；其它形状 → `ConfigurationError` |
| `members[].aliases` | — | 同上 |
| `github.repositories` | ✅ 非空 | |
| `github.token_env` | — | 默认 `GITHUB_TOKEN` |
| `lark.app_id_env` / `app_secret_env` | — | 默认 `LARK_APP_ID` / `LARK_APP_SECRET` |
| `lark.chat_id` | — | 缺省时 `lark_scope_chat` 成为必需项 |
| `lark.tasklist_id` | — | 空 = 全部清单 |
| `lark.webhook_url_env` | — | 默认 `LARK_WEBHOOK_URL` |
| `lark.bot_keyword` | — | 机器人关键词校验用 |
| `lark.keywords` / `excluded_keywords` | — | 消息过滤 |
| `smtp.host_env` / `port_env` / `username_env` / `password_env` / `from_env` | — | 默认同名环境变量 |
| `smtp.recipients` | — | 空则不推邮件（该通道记失败） |
| `storage.sqlite_path` | ✅ | |
| `storage.reports_dir` | — | 默认 `reports` |

必填段：`team`、`members`、`github`、`lark`、`smtp`、`storage`（`network`、`schedule` 可选）。

**所有密钥类字段只存"环境变量名"，不存真实值。**

---

## 八、环境变量契约

| 变量 | 使用者 |
| --- | --- |
| `GITHUB_TOKEN` | GitHub 采集与 `--check` |
| `LARK_APP_ID` / `LARK_APP_SECRET` | 飞书任务、飞书消息、`--check` |
| `LARK_WEBHOOK_URL` | 飞书群机器人 |
| `SMTP_HOST` / `SMTP_PORT` / `SMTP_USERNAME` / `SMTP_PASSWORD` / `SMTP_FROM` | 邮件 |
| `CRON_SCHEDULE` / `CRON_TZ` | 仅容器内 cron |
| `DOCKER_DNS` | 仅 compose（容器 DNS） |

注入顺序：进程环境变量（最高优先）→ `.env`（`config.yaml` 同目录 → 当前目录）。

---

## 九、外部服务契约

| 用途 | 方法与路径 |
| --- | --- |
| 列出提交 | `GET {api}/repos/{owner}/{repo}/commits`（`per_page=100`，`Link: rel="next"` 翻页） |
| 提交详情 | `GET {api}/repos/{owner}/{repo}/commits/{sha}`（取 `stats`） |
| 配额自检 | `GET {api}/rate_limit` |
| 飞书令牌 | `POST {feishu}/open-apis/auth/v3/tenant_access_token/internal` |
| 任务列表 | `GET {feishu}/open-apis/task/v2/tasks` |
| 群消息 | `GET {feishu}/open-apis/im/v1/messages` |
| 群列表（自检） | `GET {feishu}/open-apis/im/v1/chats` |
| 机器人推送 | `POST <webhook_url>` |

需要理解的飞书错误码：

| `code` | 含义 | 是否可重试 |
| --- | --- | --- |
| `0` | 成功 | — |
| `99991663` / `99991664` / `99991668` | token 失效 | 刷新 token 后重试 1 次 |
| `99991672` | 缺 scope | ❌ 刷新无效 |
| `99992402` | 参数校验失败（常见：`page_size > 50`） | ❌ |
| `230002` | 机器人不在该群 | ❌ |
| `19024` | 消息不含机器人要求的关键词 | ❌ |
| `19021` | 签名不匹配 | ❌ |

---

## 十、持久化契约

**SQLite**（`daily_reports`，`report_date` 唯一）：

| 列 | 类型 | 约束 |
| --- | --- | --- |
| `id` | INTEGER | 主键，自增 |
| `report_date` | TEXT | `NOT NULL UNIQUE` |
| `team` | TEXT | `NOT NULL` |
| `markdown` | TEXT | `NOT NULL` |
| `html` | TEXT | `NOT NULL` |
| `created_at` | TEXT | `DEFAULT CURRENT_TIMESTAMP`（UTC，**重跑不更新**） |

同名日期 upsert，只更新 `team` / `markdown` / `html`。因此：

- 用 `report_date` 作查询键，**不要用 `id`**（upsert 会消耗自增序列）
- 不能用 `created_at` 判断"是否刚更新"

**文件**：`<reports_dir>/<YYYY-MM-DD>.md` 与 `.html`，同日重写；写入失败只记日志，不阻断推送。

---

## 十一、日志契约

每行一个 JSON 对象，固定字段 `timestamp`（UTC ISO 8601）、`level`、`logger`、`message`；`log_extra()` 传入的键去掉 `extra_` 前缀后平铺在同一层。

调度与排障依赖的事件名（改名会破坏现有排查习惯与文档）：

| 事件 | 关键字段 |
| --- | --- |
| `Daily report started` | `report_date`、`team` |
| `Collection finished` | `count_github`、`count_lark_task`、`count_lark_msg`、`failed_sources` |
| `All data sources failed; no daily report generated` | `failed_sources` |
| `Daily report exported to files` | `files` |
| `Push finished` | `push_email`、`push_lark_bot` |
| `Daily report finished` | `duration_seconds`、各 `count_*`、各 `push_*` |
| `Skipped daily report for non-working day` | `report_date` |
| `Check result` | `check`、`ok`、`detail` |

---

## 十二、稳定性分级与变更流程

| 级别 | 内容 | 改动要求 |
| --- | --- | --- |
| **稳定** | `config.yaml` 键、环境变量名、CLI 参数与退出码、SQLite 表结构与文件名、`collect()` 返回的记录字段 | 同步改调用方 + 本文档 + `TESTING.md`，并在 `DECISIONS.md` 记录理由 |
| **受限** | `collect()` / `send()` 的签名与失败语义、`generate()` 入参宽容度 | 同上；属于破坏性变更 |
| **内部** | 所有下划线前缀函数、`params` 测试注入点、日志 `extra` 字段名 | 可自由重构，但需保证测试仍通过 |

已知的契约变更记录：`CommitRecord` 由 7 字段增至 8 字段（新增 `author_email`），见 `DECISIONS.md` 的 ADR-026。
