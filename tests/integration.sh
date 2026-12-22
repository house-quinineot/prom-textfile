#!/usr/bin/env bash
# 集成测试：用真实 node_exporter 验证 prom-textfile 产出的 .prom 能被 textfile collector 正确读取。
#   源 exporter : 127.0.0.1:19101，关闭 textfile collector，作为被拉取的目标
#   宿 exporter : 127.0.0.1:19100，开启 textfile collector，读取 prom-textfile 的输出
#   安全 exporter : 127.0.0.1:19102，https + 要求客户端证书 + basic auth，证书用 tests/certs
# 需要 htpasswd（apache2-utils / httpd-tools）生成 basic auth 的 bcrypt 密码
set -euo pipefail
command -v htpasswd >/dev/null || { echo "FAIL: htpasswd not found, install apache2-utils" >&2; exit 1; }

VER="${NODE_EXPORTER_VERSION:-1.9.1}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
PIDS=()
cleanup() {
  # macOS 自带 bash 3.2：set -u 时空数组 "${PIDS[@]}" 会报 unbound variable
  for p in ${PIDS[@]+"${PIDS[@]}"}; do kill "$p" 2>/dev/null || true; done
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

wait_up() {
  for _ in $(seq 1 50); do
    curl -sf "$@" >/dev/null && return 0
    sleep 0.2
  done
  fail "$1 not up"
}

# 下载并校验 node_exporter
# linux / macOS，amd64 / arm64
OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
case "$(uname -m)" in
  x86_64) ARCH=amd64 ;;
  aarch64 | arm64) ARCH=arm64 ;;
  *) ARCH="$(uname -m)" ;;
esac
TAR="node_exporter-${VER}.${OS}-${ARCH}.tar.gz"
BASE="https://github.com/prometheus/node_exporter/releases/download/v${VER}"
curl -sSfL -o "$WORK/$TAR" "$BASE/$TAR"
curl -sSfL -o "$WORK/sha256sums.txt" "$BASE/sha256sums.txt"
# macOS 没有 sha256sum
if command -v sha256sum >/dev/null; then SHA256="sha256sum"; else SHA256="shasum -a 256"; fi
(cd "$WORK" && grep " $TAR\$" sha256sums.txt | $SHA256 -c -)
mkdir "$WORK/bin" "$WORK/textfile" "$WORK/conf"
tar xzf "$WORK/$TAR" -C "$WORK/bin" --strip-components=1
NE="$WORK/bin/node_exporter"

"$NE" --web.listen-address=127.0.0.1:19101 --no-collector.textfile >/dev/null 2>&1 &
PIDS+=($!)
"$NE" --web.listen-address=127.0.0.1:19100 --collector.textfile.directory="$WORK/textfile" >/dev/null 2>&1 &
PIDS+=($!)
CERTS="$ROOT/tests/certs"
NE_USER=scraper
NE_PASS='s3cret:pw'
printf '%s\n' "$NE_PASS" > "$WORK/conf/password"
cat > "$WORK/web.yml" <<WEB
tls_server_config:
  cert_file: $CERTS/server.pem
  key_file: $CERTS/server-key.pem
  client_auth_type: RequireAndVerifyClientCert
  client_ca_file: $CERTS/ca.pem
basic_auth_users:
  $NE_USER: $(htpasswd -nbBC 10 "" "$NE_PASS" | tr -d ':\n')
WEB
"$NE" --web.listen-address=127.0.0.1:19102 --web.config.file="$WORK/web.yml" --no-collector.textfile >/dev/null 2>&1 &
PIDS+=($!)
wait_up http://127.0.0.1:19101/metrics
wait_up http://127.0.0.1:19100/metrics
wait_up https://127.0.0.1:19102/metrics --cacert "$CERTS/ca.pem" --cert "$CERTS/client.pem" --key "$CERTS/client-key.pem" \
  -u "$NE_USER:$NE_PASS"

# 自定义 label：labels 里的 mode 与 node_cpu_seconds_total 自带的 mode 冲突，原值应改名为 exported_mode
# 这里不用 labels_overwrite 覆盖 mode：多个 cpu mode 会变成重复 series，node_exporter 会报错
cat > "$WORK/conf/it.ini" <<CONF
[DEFAULT]
labels : env=it,team="a,b"

[node]
name : node
url : http://127.0.0.1:19101/metrics
interval : 1
labels : mode=custom

[down]
name : down
url : http://127.0.0.1:1/metrics
interval : 1

# https + 客户端证书 + basic auth（密码从文件读）
[secure]
name : secure
url : https://127.0.0.1:19102/metrics
interval : 1
url_ca_file : $CERTS/ca.pem
url_cert_file : $CERTS/client.pem
url_key_file : $CERTS/client-key.pem
url_username : $NE_USER
url_password_file : $WORK/conf/password

# 跳过服务端证书校验，但仍要客户端证书和密码
[secure_skip_verify]
name : secure_skip_verify
url : https://127.0.0.1:19102/metrics
interval : 1
url_insecure_skip_verify : true
url_cert_file : $CERTS/client.pem
url_key_file : $CERTS/client-key.pem
url_username : $NE_USER
url_password : $NE_PASS

# 分别限定 TLS 1.2 和 TLS 1.3
[secure_tls12]
name : secure_tls12
url : https://127.0.0.1:19102/metrics
interval : 1
url_ca_file : $CERTS/ca.pem
url_cert_file : $CERTS/client.pem
url_key_file : $CERTS/client-key.pem
url_username : $NE_USER
url_password : $NE_PASS
url_tls_min_version : TLS12
url_tls_max_version : TLS12

[secure_tls13]
name : secure_tls13
url : https://127.0.0.1:19102/metrics
interval : 1
url_ca_file : $CERTS/ca.pem
url_cert_file : $CERTS/client.pem
url_key_file : $CERTS/client-key.pem
url_username : $NE_USER
url_password : $NE_PASS
url_tls_min_version : TLS13

# 以下应失败：密码错误、没有客户端证书、不信任服务端证书
[secure_bad_password]
name : secure_bad_password
url : https://127.0.0.1:19102/metrics
interval : 1
url_ca_file : $CERTS/ca.pem
url_cert_file : $CERTS/client.pem
url_key_file : $CERTS/client-key.pem
url_username : $NE_USER
url_password : wrong

[secure_no_client_cert]
name : secure_no_client_cert
url : https://127.0.0.1:19102/metrics
interval : 1
url_ca_file : $CERTS/ca.pem
url_username : $NE_USER
url_password : $NE_PASS

[secure_untrusted]
name : secure_untrusted
url : https://127.0.0.1:19102/metrics
interval : 1
url_ca_file : $CERTS/other-ca.pem
url_cert_file : $CERTS/client.pem
url_key_file : $CERTS/client-key.pem
url_username : $NE_USER
url_password : $NE_PASS
CONF

check_scrape() {
  curl -sf http://127.0.0.1:19100/metrics > "$WORK/scrape.txt"
  grep -q '^node_textfile_scrape_error 0$' "$WORK/scrape.txt" \
    || fail "textfile scrape error: $(grep node_textfile_scrape_error "$WORK/scrape.txt")"
  grep -Eq '^prom_textfile_job_up\{[^}]*prom_cronjob_name="node"[^}]*\} 1$' "$WORK/scrape.txt" \
    || fail "job_up for node != 1"
  grep -Eq '^prom_textfile_job_up\{[^}]*prom_cronjob_name="down"[^}]*\} 0$' "$WORK/scrape.txt" \
    || fail "job_up for down != 0"
  for job in secure secure_skip_verify secure_tls12 secure_tls13; do
    grep -Eq '^prom_textfile_job_up\{[^}]*prom_cronjob_name="'$job'"[^}]*\} 1$' "$WORK/scrape.txt" \
      || fail "job_up for $job != 1"
    grep -Eq '^node_cpu_seconds_total\{[^}]*prom_cronjob_name="'$job'"' "$WORK/scrape.txt" \
      || fail "no node metrics from $job"
  done
  for job in secure_bad_password secure_no_client_cert secure_untrusted; do
    grep -Eq '^prom_textfile_job_up\{[^}]*prom_cronjob_name="'$job'"[^}]*\} 0$' "$WORK/scrape.txt" \
      || fail "job_up for $job != 0"
  done
  n=$(grep -c 'prom_cronjob_name="node"' "$WORK/scrape.txt" || true)
  [ "$n" -gt 100 ] || fail "only $n relabeled node metrics"
  grep -Eq '^node_cpu_seconds_total\{[^}]*env="it",exported_mode="idle",mode="custom"[^}]*team="a,b"' "$WORK/scrape.txt" \
    || fail "custom labels / exported_mode missing on node_cpu_seconds_total"
  grep -Eq '^prom_textfile_job_up\{[^}]*env="it"[^}]*prom_cronjob_name="down"' "$WORK/scrape.txt" \
    || fail "custom labels missing on job_up"
  echo "ok: $n relabeled node metrics, https + mTLS + basic auth"
}

echo "== cron mode"
python3 "$ROOT/prom-textfile.py" -c "$WORK/conf" -p "$WORK/textfile" -s "$WORK/state"
if ls "$WORK/textfile" | grep -q '\.tmp$'; then fail "tmp file left"; fi
check_scrape

echo "== daemon mode"
rm -f "$WORK"/textfile/*
# 非交互 bash 的后台进程会继承 SIGINT=ignore，开启 job control 才能用 kill -INT 正常停止
set -m
python3 "$ROOT/prom-textfile.py" -c "$WORK/conf" -p "$WORK/textfile" -s "$WORK/state" --daemon >/dev/null 2>&1 &
DPID=$!
PIDS+=($DPID)
set +m
daemon_check() {
  check_scrape
  count=$(grep -E '^prom_textfile_job_count\{[^}]*prom_cronjob_name="node"' "$WORK/scrape.txt" | awk '{print $NF}')
  [ "$count" -ge 2 ] || fail "daemon job_count=$count, expected >= 2"
}
# https + basic auth（bcrypt）的抓取在 CI 上要几秒：等到所有 job 都写出结果且至少跑了两轮，最多 30 秒
for _ in $(seq 1 30); do
  sleep 1
  (daemon_check) >/dev/null 2>&1 && break
done
daemon_check
kill -INT "$DPID"
for _ in $(seq 1 50); do
  kill -0 "$DPID" 2>/dev/null || break
  sleep 0.2
done
kill -0 "$DPID" 2>/dev/null && fail "daemon did not stop on SIGINT"
rc=0
wait "$DPID" || rc=$?
[ "$rc" -eq 0 ] || fail "daemon exit code $rc"

echo "integration OK"
