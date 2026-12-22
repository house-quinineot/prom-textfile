[toc]

# prom textfile

[English](readme.md) | 中文

获取本机里所有exporter 监控数据写入到本地的node exporter textfile目录下，prometheus获取一次就可以拿到所有的机器的全部监控。

本脚本使用python3默认模块，无需安装python其他模块。需要 Python 3.8 及以上，支持 Linux、macOS、Windows；Windows 上写入 windows_exporter 的 textfile 目录，见 [Windows](#windows)。RHEL 8、openSUSE Leap 15 默认的 `python3` 是 3.6，请安装发行版自带的 `python3.11`（RHEL 8）/ `python311`（Leap 15）包，并用 `python3.11` 运行。

可以使用supervisor或systemd来启动或管理进程。也可以定时任务

*使用 supervisor 记得开启node exporter 监控supervisor参数。*

配置文件支持多文件，文件内多配置

# run

```sh
python3 prom-textfile.py -c /etc/prom-textfile -p /var/lib/prometheus/node-exporter --debug
```

| 参数 | 默认值 | 说明 |
|---|---|---|
| `-c, --config_path` | `/etc/prom-textfile` | 单个配置文件，或配置目录（读取其中所有 `*.ini`） |
| `-p, --prometheus_node_exporter_textfile_path` | `/var/lib/prometheus/node-exporter` | node exporter / windows_exporter textfile 目录 |
| `-s, --state_path` | `/var/lib/prom-textfile/state` | cron 模式的运行计数文件目录 |
| `-b, --buffer_path` | `/var/lib/prom-textfile/buffer` | remote write 缓存目录 |
| `--daemon` | | 常驻运行，按 `interval` 循环；不加则跑一次退出（cron 模式） |
| `--debug` | | debug 日志 |

以上是 Linux 和 macOS 的默认值，Windows 的默认值见 [Windows](#windows)。

# config

`*.ini` 中每个 section 是一个 job，输出文件名为 `<配置文件名>_<section>.prom`。

```ini
[node]
name : node
url : http://localhost:9100/metrics
interval : 30
```

| 配置项 | 说明 |
|---|---|
| `name` | job 名称，作为 label `prom_cronjob_name` |
| `url` | exporter 的 metrics 地址，`http://` 或 `https://` |
| `url_*` | 可选，抓取 `url` 时的认证和 TLS，见 [抓取认证与 TLS](#抓取认证与-tls) |
| `interval` | 抓取间隔（秒，daemon 模式） |
| `prometheus_url` | 可选，remote write 地址，见 [remote write](#remote-write) |
| `labels` | 可选，自定义 label；与抓到的同名 label 冲突时原值保留为 `exported_<name>`，见 [自定义 label](#自定义-label) |
| `labels_overwrite` | 可选，自定义 label；与抓到的同名 label 冲突时直接覆盖，见 [自定义 label](#自定义-label) |

`[DEFAULT]` 中的配置对同一文件里的所有 job 生效，`[DEFAULT]` 本身不是 job。

## 抓取认证与 TLS

exporter 开启了 Basic auth、bearer token 或 TLS 时（如 node_exporter 的 `--web.config.file`）：

```ini
[node]
name : node
url : https://localhost:9100/metrics
interval : 30
# Basic auth
url_username : user
url_password_file : /etc/prom-textfile/node.password
# 或 bearer token，同时配置时 bearer token 优先
# url_bearer_token_file : /etc/prom-textfile/node.token
# 签发 exporter 证书的 CA；不配置时用系统 CA
url_ca_file : /etc/prom-textfile/ca.pem
# 客户端证书，exporter 要求客户端证书（mTLS）时配置
url_cert_file : /etc/prom-textfile/client.pem
url_key_file : /etc/prom-textfile/client-key.pem
```

| 配置项 | 说明 |
|---|---|
| `url_username`、`url_password` | Basic auth |
| `url_password_file` | 从文件读密码（去掉末尾换行） |
| `url_bearer_token` | `Authorization: Bearer <token>`，优先于 Basic auth |
| `url_bearer_token_file` | 从文件读 token |
| `url_ca_file` | 校验 exporter 证书用的 CA 文件（PEM） |
| `url_cert_file`、`url_key_file` | mTLS 客户端证书和私钥（PEM）；私钥在 `url_cert_file` 里时可以不配 `url_key_file` |
| `url_insecure_skip_verify` | `true` 时不校验 exporter 的证书和主机名，只用于测试 |
| `url_tls_min_version`、`url_tls_max_version` | `TLS10`、`TLS11`、`TLS12` 或 `TLS13`，与 prometheus 的 `min_version` 取值相同。默认用 python 和系统 openssl 的默认值，python 3.10 起为 TLS 1.2 和 1.3 |

- `*_file` 每次抓取都重新读取，更换密码或 token 后不用重启。同时配置了值和 `*_file` 时用值。
- 用 `*_file` 并设权限 `0600`，密码不写在 ini 里。日志中密码和 token 显示为 `<secret>`。
- 重定向后不再发送 `Authorization` 头。
- CI 在每个 python 版本和 Linux 发行版上测试 TLS 1.2 和 1.3。`TLS10` / `TLS11` 只有系统 openssl 仍允许时才能用，目前多数发行版已禁用。python 3.10 起只配 `url_tls_max_version : TLS11` 不够，还要配 `url_tls_min_version`。
- 共用的配置放 `[DEFAULT]`，对文件里所有 job 生效。
- 文件读不到或配置不合法时记录错误，该 job 的 `prom_textfile_job_up` 为 `0`，其他 job 照常运行。

## 自定义 label

给 job 的所有指标加 label，包括 `prom_textfile_job_up`、`prom_textfile_job_count`，本地 textfile 和 remote write 都生效。`prom_textfile_remote_write_*` 状态指标和 `prom-textfile.prom` 不加。

有两个配置项，区别只在抓到的指标已有同名 label 时：

| 配置项 | 抓到 `env="dev"`，配置 `env=prod` |
|---|---|
| `labels` | `env="prod",exported_env="dev"`：合并，保留原值，与 prometheus `honor_labels: false` 相同 |
| `labels_overwrite` | `env="prod"`：强制覆盖，丢弃原值 |

```ini
[DEFAULT]
# 这个文件里的所有 job
labels : env=prod,team=ops
labels_overwrite : dc=sh

[node]
name : node
url : http://localhost:9100/metrics
interval : 30
# 抓到 env="dev",dc="bj"，结果 env="prod",exported_env="dev",dc="sh",team="ops"

[mysql]
name : mysql
url : http://localhost:9104/metrics
interval : 30
# 和 [DEFAULT] 按名字合并：env=staging、team="db,ops"、dc=sh（覆盖）
labels : env=staging,team="db,ops"

[redis]
name : redis
url : http://localhost:9121/metrics
interval : 30
# 空值去掉 [DEFAULT] 里的 label：只剩 env=prod,team=ops
labels_overwrite : dc=
```

- 格式：`name=value`，逗号分隔；值含逗号或 `"` 时用双引号：`team="db,ops"`、`q="say \"hi\""`。
- 两个配置项都按 label 名合并，后面的优先：`[DEFAULT] labels` < `[DEFAULT] labels_overwrite` < job `labels` < job `labels_overwrite`。空值表示这个 job 去掉该 label，不管它来自哪个配置项。
- label 名必须匹配 `[a-zA-Z_][a-zA-Z0-9_]*`，`__` 和 `prom_cronjob_` 开头的是保留名。不合法的项记录错误后忽略，job 照常运行。
- 用 `labels_overwrite` 覆盖用来区分 series 的 label（如 `cpu`、`mode`）要小心：不同 series 会变成重复的，node exporter 会拒绝这个文件。

# remote write

配置中含有 `prometheus_url` 的 job，抓到的数据不写 textfile 目录，而是通过 [Prometheus Remote Write 1.0](https://prometheus.io/docs/specs/prw/remote_write_spec/) 直接写到远端 prometheus（protobuf + snappy 用标准库实现，无需额外依赖）。也可写入 Thanos / Mimir / VictoriaMetrics 等支持 remote write 的服务。

```ini
[node]
name : node
url : http://localhost:9100/metrics
interval : 30
prometheus_url : http://prometheus.example.com:9090/api/v1/write
# 可选认证，同时配置时 bearer token 优先
prometheus_username : user
prometheus_password : pass
prometheus_bearer_token : token
# 或从文件读取，每次上传都重新读
# prometheus_password_file : /etc/prom-textfile/rw.password
# prometheus_bearer_token_file : /etc/prom-textfile/rw.token
```

远端 prometheus 需要开启 remote write 接收：

```sh
prometheus --web.enable-remote-write-receiver ...
```

## 缓存与补传

每次抓取的数据先写到 `<buffer_path>/<prom_file_name>/<抓取时间毫秒>.prom`，再按时间从旧到新上传，上传成功后删除：

| 远端返回 | 处理 |
|---|---|
| 2xx | 删除缓存文件 |
| 400 | 数据本身被拒绝（如超出时间范围），移到 `rejected/`，继续上传下一个 |
| 其他错误、网络不可用 | 保留缓存，本轮停止，下个周期从最旧的开始补传 |

- 每个 job 最多缓存 24 小时、500MB（`buffer` 和 `rejected/` 分别计算），超出删除最旧的数据。
- 每个 job 的缓存目录有文件锁，cron 模式下前一次补传还没结束时，后一次只写缓存不上传。
- prometheus 默认只接受最近约 1~2 小时内的样本，断网超过这个时间的数据补传会被拒绝（400，进入 `rejected/`）。需要补传更久的数据，在远端 prometheus 配置：

```yaml
storage:
  tsdb:
    out_of_order_time_window: 24h
```

## 状态监控

remote write 状态写到本地 textfile `<prom_file_name>_remote_write.prom`，远端不可用时也能通过 node exporter 告警：

| 指标 | 说明 |
|---|---|
| `prom_textfile_remote_write_up` | 最近一次上传是否成功（1/0） |
| `prom_textfile_remote_write_buffer_files` | 等待上传的缓存文件数 |
| `prom_textfile_remote_write_rejected_files` | 被远端拒绝的文件数 |

# test

单元测试，仅依赖 python3 标准库：

```sh
python3 -m unittest discover -s tests -v
```

集成测试，会下载 node_exporter（校验 sha256）并启动三个实例，验证 cron/daemon 两种模式的输出能被 textfile collector 正常读取（`node_textfile_scrape_error 0`）。第三个实例要求 https、客户端证书和 Basic auth：配置正确时能抓到（包括只用 TLS 1.2、只用 TLS 1.3），密码错误、没有客户端证书、CA 不匹配时失败。测试证书在 `tests/certs`（用 `tests/certs/gen.sh` 重新生成；私钥是公开的，只用于测试）。需要 Linux 或 macOS（amd64 / arm64）、bash、curl、htpasswd（apache2-utils / httpd-tools；macOS 自带），占用端口 19100/19101/19102：

```sh
tests/integration.sh
# 指定 node_exporter 版本，默认 1.9.1
NODE_EXPORTER_VERSION=1.9.1 tests/integration.sh
```

remote write 集成测试，会下载 prometheus（校验 sha256），先在 prometheus 未启动时缓存数据，再启动 prometheus 验证补传和写入的数据。同时覆盖认证：无认证、basic auth（另起一个带 `--web.config.file` 的 prometheus）、bearer token（prometheus 本身不支持 bearer token，用一个小代理放在前面）。每种情况先用错误凭据（401，数据留在缓存），再用正确凭据（补传）。需要 `htpasswd`（apache2-utils / httpd-tools），占用端口 19090/19091/19092/19102：

```sh
tests/integration_remote_write.sh
# 指定 prometheus 版本，默认 3.5.0
PROMETHEUS_VERSION=3.5.0 tests/integration_remote_write.sh
```

root 场景测试（只在 CI 跑：需要免密 sudo，会写 `/var/lib/prom-textfile` 并设置 `fs.protected_regular=2`）：安装脚本后用 sudo 运行，`-c` 指向单个配置文件，`/tmp` 下留有普通用户创建的旧 `/tmp/prom-text-self.txt`：

```sh
tests/root_scenario.sh
```

Windows 集成测试（PowerShell 7）：下载 windows_exporter（校验 sha256）并启动两个实例，验证输出能被 textfile collector 正常读取（`windows_exporter_collector_success{collector="textfile"} 1`，每个文件都有 `windows_textfile_mtime_seconds`），中文 label 为 UTF-8、换行为 LF。覆盖 cron 模式跑两次（exporter 正在读的文件也要能替换）和 daemon 模式。占用端口 19182/19183：

```powershell
pwsh tests/integration_windows.ps1
# 指定 windows_exporter 版本，默认 0.32.2
$env:WINDOWS_EXPORTER_VERSION = '0.32.2'; pwsh tests/integration_windows.ps1
```

# CI

GitHub Actions 配置在 `.github/workflows/`：

| workflow | 触发 | 内容 |
|---|---|---|
| `test.yml` | push 到非 main 分支 | 最新正式版 Python 语法检查 + 单元测试 |
| `full.yml` | 所有 pull request、push 到 main、手动触发（workflow_dispatch） | 按 Python 版本（Ubuntu、macOS、Windows 上各跑一遍）和 Linux 发行版分别跑单元测试（见下表），通过后跑集成测试：Linux 和 macOS 上跑 node_exporter 和 remote write，Windows 上跑 windows_exporter |

`full.yml` 测试矩阵：

| 维度 | 覆盖 |
|---|---|
| Python 版本 | 3.8 到最新正式版的每个小版本（`actions/setup-python`）。版本列表在运行时从 setup-python 的 [versions manifest](https://github.com/actions/python-versions) 读取，新的正式版可用后自动加入测试；目前为 3.8–3.15 |
| 操作系统 | `ubuntu-24.04`、`macos-latest`（arm64）、`windows-latest`，每个系统上跑上面所有 Python 版本 |
| Linux 发行版 | 每个发行版最新的稳定版本：Ubuntu 26.04、Debian 13、RHEL UBI 10、Fedora latest、Amazon Linux 2023、openSUSE Leap 16.0 / Tumbleweed |

发行版测试在容器中运行，使用发行版自带的 `python3`。

来自 fork 的 pull request，首次运行 workflow 需要仓库维护者在 PR 页面批准。

# add default job label

`{prom_cronjob_interval="interval",prom_cronjob_name="job name",prom_cronjob_url="url"}`

# 增加监控项

| 指标 | 说明 |
|---|---|
| `prom_textfile_job_up` | 最近一次抓取是否成功（1/0） |
| `prom_textfile_job_count` | job 运行次数 |

# install

## install prom-textfile

```sh
sudo mkdir -p /etc/prom-textfile
sudo curl -L 'https://raw.githubusercontent.com/yaule/prom-textfile/main/prom-textfile.py' -o /usr/bin/prom-textfile
sudo chmod +x /usr/bin/prom-textfile
```

## systemd config scripts

### install

```sh
sudo tee /usr/lib/systemd/system/prom-textfile.service<<-EOF
[Unit]
Description=prom-textfile
Documentation=man:prom-textfile
Documentation=https://github.com/yaule/prom-textfile
[Service]
ExecStart=/usr/bin/prom-textfile --daemon
[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl restart prom-textfile
sudo systemctl enable prom-textfile
```

### remove

```sh
sudo systemctl stop prom-textfile
sudo systemctl disable prom-textfile
sudo rm -rf /etc/prom-textfile /usr/bin/prom-textfile /usr/lib/systemd/system/prom-textfile.service
sudo systemctl daemon-reload
```

## supervisor
### install

```sh
sudo mkdir -p /etc/prom-textfile
sudo apt install supervisor -y
# supervisord config
sudo tee /etc/supervisor/supervisord.conf<<-EOF
[unix_http_server]
file=/var/run/supervisor.sock   ; (the path to the socket file)
chmod=0700                       ; sockef file mode (default 0700)
[inet_http_server]
port=localhost:9001
[supervisord]
logfile=/var/log/supervisor/supervisord.log ; (main log file;default $CWD/supervisord.log)
pidfile=/var/run/supervisord.pid ; (supervisord pidfile;default supervisord.pid)
childlogdir=/var/log/supervisor            ; ('AUTO' child log dir, default $TEMP)
[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface
[supervisorctl]
serverurl=unix:///var/run/supervisor.sock ; use a unix:// URL  for a unix socket
[include]
files = /etc/supervisor/conf.d/*.conf
EOF

sudo systemctl start supervisor
sudo systemctl enable supervisor

# supervisor prom-textfile config
sudo tee /etc/supervisor/conf.d/prom-textfile.conf <<-EOF
[program:prom-textfile]
command=/usr/bin/prom-textfile --daemon
process_name=%(program_name)s
numprocs=1
minfds = 10000
minprocs = 10000
umask=022
autostart=true
startsecs=10
startretries=3
exitcodes=0
stopsignal=TERM
stopwaitsecs=10
stopasgroup=false
killasgroup=false
user=root
EOF
sudo supervisorctl reload
# enable prometheus node exporter supervisor
sudo tee /etc/default/prometheus-node-exporter <<-EOF
ARGS="--collector.supervisord"
EOF
sudo systemctl restart prometheus-node-exporter
```
### remove

```sh
sudo rm -rf /etc/prom-textfile
sudo rm -f /etc/supervisor/conf.d/prom-textfile.conf
sudo supervisorctl reload
# remove supervisor
sudo apt remove supervisor -y
```

## cron job

### install

```sh
sudo tee /usr/lib/systemd/system/prom-textfile.timer <<-EOF
[Unit]
Description=Run prom-textfile every 1 minute
[Timer]
OnBootSec=0
OnUnitActiveSec=1min
[Install]
WantedBy=timers.target
EOF
sudo tee /usr/lib/systemd/system/prom-textfile.service <<-EOF
[Unit]
Description=Collect textfile metrics for prometheus-node-exporter
[Service]
Type=oneshot
ExecStart=/bin/bash -c "/usr/bin/prom-textfile"
EOF
sudo systemctl daemon-reload
sudo systemctl enable prom-textfile.timer
sudo systemctl start prom-textfile.service prom-textfile.timer
```

### remove

```sh
sudo systemctl disable prom-textfile.timer prom-textfile.service
sudo systemctl stop prom-textfile.service prom-textfile.timer
sudo rm -f /usr/lib/systemd/system/prom-textfile.timer
sudo rm -f /usr/lib/systemd/system/prom-textfile.service
sudo systemctl daemon-reload
```

## Windows

抓取本机 exporter，写入 [windows_exporter](https://github.com/prometheus-community/windows_exporter) 的 textfile 目录。Python 3 需要为所有用户安装，`SYSTEM` 账户才能运行。用管理员身份运行 PowerShell：

```powershell
New-Item -ItemType Directory -Force "$env:ProgramFiles\prom-textfile", "$env:ProgramData\prom-textfile" | Out-Null
Invoke-WebRequest 'https://raw.githubusercontent.com/yaule/prom-textfile/main/prom-textfile.py' `
  -OutFile "$env:ProgramFiles\prom-textfile\prom-textfile.py"
```

`*.ini` 配置文件放在 `%ProgramData%\prom-textfile`，保存为 UTF-8。

Windows 上的默认值：

| 参数 | 默认值 |
|---|---|
| `-c` | `%ProgramData%\prom-textfile` |
| `-p` | `%ProgramFiles%\windows_exporter\textfile_inputs`（windows_exporter `--collector.textfile.directories` 的默认值） |
| `-s` | `%ProgramData%\prom-textfile\state` |
| `-b` | `%ProgramData%\prom-textfile\buffer` |

windows_exporter 需要开启 textfile collector，如 `--collectors.enabled=[defaults],textfile`。

### 安装为计划任务

开机时以 `SYSTEM` 身份用 daemon 模式启动，停止后每分钟重启：

```powershell
$python = (Get-Command python).Source
$action = New-ScheduledTaskAction -Execute $python `
  -Argument "`"$env:ProgramFiles\prom-textfile\prom-textfile.py`" --daemon"
$settings = New-ScheduledTaskSettingsSet -ExecutionTimeLimit ([TimeSpan]::Zero) `
  -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName prom-textfile -Action $action -Trigger (New-ScheduledTaskTrigger -AtStartup) `
  -Settings $settings -User SYSTEM -RunLevel Highest
Start-ScheduledTask -TaskName prom-textfile
```

### 删除

```powershell
Stop-ScheduledTask -TaskName prom-textfile
Unregister-ScheduledTask -TaskName prom-textfile -Confirm:$false
Remove-Item -Recurse -Force "$env:ProgramFiles\prom-textfile", "$env:ProgramData\prom-textfile"
```

## macOS launchd

默认值和 Linux 相同。`-p` 设为 node exporter `--collector.textfile.directory` 配置的目录。`/usr/bin/python3` 来自 Xcode Command Line Tools，也可以用 Homebrew 的 `python3`。

### 安装

```sh
sudo mkdir -p /etc/prom-textfile /usr/local/bin
sudo curl -L 'https://raw.githubusercontent.com/yaule/prom-textfile/main/prom-textfile.py' -o /usr/local/bin/prom-textfile
sudo chmod +x /usr/local/bin/prom-textfile
sudo tee /Library/LaunchDaemons/prom-textfile.plist <<-EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>prom-textfile</string>
  <key>ProgramArguments</key>
  <array>
    <string>/usr/bin/python3</string>
    <string>/usr/local/bin/prom-textfile</string>
    <string>--daemon</string>
    <string>-p</string>
    <string>/var/lib/prometheus/node-exporter</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>/var/log/prom-textfile.log</string>
</dict>
</plist>
EOF
sudo launchctl bootstrap system /Library/LaunchDaemons/prom-textfile.plist
```

### 删除

```sh
sudo launchctl bootout system/prom-textfile
sudo rm -rf /etc/prom-textfile /usr/local/bin/prom-textfile /Library/LaunchDaemons/prom-textfile.plist
```

# 授权协议

[GNU General Public License v3.0](LICENSE)
