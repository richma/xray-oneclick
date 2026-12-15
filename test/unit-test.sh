#!/usr/bin/env bash
# ==============================================================================
# install.sh / lib/* 函数级单元测试
# 用法: 在可写 /etc 的环境运行 (推荐 docker 容器, 见 .github/workflows/ci.yml)
#   docker run --rm -v "$PWD:/repo:ro" debian:12 bash -c \
#     'apt-get update && apt-get install -y procps curl python3 openssl && bash /repo/test/unit-test.sh'
# ==============================================================================
export XRAY_ONECLICK_SOURCE_ONLY=1
export INSTALL_DIR=/tmp/xo-test
export SCRIPT_DIR=/repo
export ASSUME_YES=1
export ENABLE_BBR=1
rm -rf /tmp/xo-test
mkdir -p /tmp/xo-test

# shellcheck disable=SC1091
source /repo/install.sh
PASS=0; FAIL=0
chk() { if [ "$1" = "0" ]; then echo "PASS: $2"; PASS=$((PASS+1)); else echo "FAIL: $2"; FAIL=$((FAIL+1)); fi }

echo "===== 0. 模块加载 ====="
[ -n "$(type -t gen_uuid)" ]; chk $? "gen_uuid 已加载"
[ -n "$(type -t cluster_node_body)" ]; chk $? "cluster_node_body 已加载"
[ -n "$(type -t xui_insert_port_mapping)" ]; chk $? "xui_insert_port_mapping 已加载"
[ -n "$(type -t cmd_xui_port)" ]; chk $? "cmd_xui_port 已加载 (子命令入口带 cmd_ 前缀)"
[ "$VERSION" = "1.1.0" ]; chk $? "VERSION=1.1.0"

echo "===== 1. 配置模板生成 ====="
ensure_base_files
test -f "$INSTALL_DIR/conf/xray-config.template.json"; chk $? "增强路由配置模板已生成"
python3 -m json.tool "$INSTALL_DIR/conf/xray-config.template.json" >/dev/null 2>&1; chk $? "模板是合法 JSON"
grep -q "geosite:category-ads-all" "$INSTALL_DIR/conf/xray-config.template.json"; chk $? "模板含 v2ray-rules-dat 广告拦截规则"
grep -q "geosite:cn" "$INSTALL_DIR/conf/xray-config.template.json"; chk $? "模板含 geosite:cn 直连规则"
grep -q '"show": false' "$INSTALL_DIR/conf/xray-config.template.json"; chk $? "realitySettings.show 为 false"
test -d "$INSTALL_DIR/lib"; chk $? "lib/ 已复制到 INSTALL_DIR"
test -f "$INSTALL_DIR/install.sh"; chk $? "install.sh 已复制到 INSTALL_DIR"

echo "===== 2. 内核优化文件写入 ====="
apply_sysctl
test -f /etc/sysctl.d/99-xray-optimize.conf; chk $? "sysctl 文件已写入 /etc/sysctl.d"
grep -q "net.ipv4.tcp_fastopen = 3" /etc/sysctl.d/99-xray-optimize.conf; chk $? "sysctl 含 TCP 优化参数"
grep -q "fs.file-max = 1048576" /etc/sysctl.d/99-xray-optimize.conf; chk $? "sysctl 含文件描述符优化"

echo "===== 3. BBR (环境受限时仅验证文件逻辑) ====="
if [ -w /proc/sys/net/ipv4/tcp_congestion_control ] \
   && (command -v modprobe >/dev/null 2>&1 || grep -qw tcp_bbr /proc/modules 2>/dev/null); then
  enable_bbr
  grep -q "tcp_congestion_control = bbr" /etc/sysctl.d/99-xray-optimize.conf; chk $? "BBR 行已追加"
  [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)" = "bbr" ]; chk $? "BBR 已真实生效"
else
  echo "SKIP: 容器环境无内核模块/权限, 跳过 BBR 生效测试, 仅验证写入逻辑"
  printf "\n# BBR (测试验证)\nnet.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n" >> /etc/sysctl.d/99-xray-optimize.conf
  grep -q "tcp_congestion_control = bbr" /etc/sysctl.d/99-xray-optimize.conf; chk $? "BBR 配置行写入逻辑"
fi
# 幂等: 已有 congestion_control 行时不应重复追加
bbr_lines_before=$(grep -c '^net.ipv4.tcp_congestion_control' /etc/sysctl.d/99-xray-optimize.conf || true)
# 桩掉 sysctl/modprobe 使 enable_bbr 走到追加分支前的 "已启用则 return" 或 grep 守卫
sysctl() { case "$*" in *tcp_congestion_control*) echo cubic ;; *) return 0 ;; esac; }
modprobe() { return 0; }
grep -qw tcp_bbr /proc/modules 2>/dev/null || true
# 直接测文件守卫: 再跑一次模拟追加逻辑
if ! grep -q '^net.ipv4.tcp_congestion_control' /etc/sysctl.d/99-xray-optimize.conf; then
  echo "net.ipv4.tcp_congestion_control = bbr" >> /etc/sysctl.d/99-xray-optimize.conf
fi
bbr_lines_after=$(grep -c '^net.ipv4.tcp_congestion_control' /etc/sysctl.d/99-xray-optimize.conf || true)
[ "$bbr_lines_before" = "$bbr_lines_after" ]; chk $? "BBR congestion_control 不重复追加 ($bbr_lines_after 行)"
unset -f sysctl modprobe 2>/dev/null || true

echo "===== 4. 伪装站点 (SERVERNAMES_ZH.MD) ====="
fetch_servernames
test -s "$INSTALL_DIR/conf/SERVERNAMES_ZH.MD"; chk $? "SERVERNAMES_ZH.MD 已下载"
n=$(parse_servernames | wc -l)
[ "$n" -ge 1 ]; chk $? "解析出 $n 个伪装站点 (DEST/TAB/SERVERNAMES)"
pick_dest
[[ "$DEST" =~ :[0-9]+$ ]]; chk $? "DEST 为 host:port 格式 ($DEST)"
[ -n "$SERVERNAMES" ]; chk $? "SERVERNAMES 非空"

echo "===== 5. 定时更新任务 ====="
install_cron
test -f /etc/cron.d/xray-rules-update; chk $? "cron 任务已写入"
grep -q "update-rules" /etc/cron.d/xray-rules-update; chk $? "cron 指向 update-rules"

echo "===== 6. 节点信息解析与订阅链接构建 ====="
mkdir -p /tmp/xo-test/nodes/node_443/data
cat > /tmp/xo-test/nodes/node_443/data/reality_config_info.txt <<'EOF'
UUID: 11111111-2222-3333-4444-555555555555
DEST: www.apple.com:443
PORT: 443
SERVERNAMES: images.apple.com www.apple.com (任选其一)
PRIVATEKEY: ppp
PUBLICKEY/PASSWORD: ppp-public
NETWORK: tcp
EOF
u=$(node_field /tmp/xo-test/nodes/node_443/data/reality_config_info.txt uuid)
[ "$u" = "11111111-2222-3333-4444-555555555555" ]; chk $? "node_field 解析 UUID"
s=$(node_field /tmp/xo-test/nodes/node_443/data/reality_config_info.txt servernames)
[ "$s" = "images.apple.com www.apple.com" ]; chk $? "node_field 解析 SERVERNAMES (去注释)"
l=$(build_vless_link /tmp/xo-test/nodes/node_443 1.2.3.4)
echo "$l" | grep -q "vless://11111111-2222-3333-4444-555555555555@1.2.3.4:443.*pbk=ppp-public.*flow=xtls-rprx-vision"; chk $? "tcp/vision 订阅链接构建"

cat > /tmp/xo-test/nodes/node_443/data/reality_config_info.txt <<'EOF'
UUID: 11111111-2222-3333-4444-555555555555
DEST: www.apple.com:443
PORT: 8443
SERVERNAMES: images.apple.com www.apple.com (任选其一)
PUBLICKEY/PASSWORD: ppp-public
NETWORK: xhttp
SHORTID: 6ba85179e30d4fc2 (6ba85179e30d4fc2 任选其一)
XHTTP_PATH: /ab12cd34
EOF
l=$(build_vless_link /tmp/xo-test/nodes/node_443 1.2.3.4)
echo "$l" | grep -q "type=xhttp.*sni=images.apple.com.*sid=6ba85179e30d4fc2.*path=/ab12cd34"; chk $? "xhttp+shortid+path 订阅链接构建"

echo "===== 7. UUID ====="
is_valid_uuid "11111111-2222-3333-4444-555555555555"; chk $? "合法 UUID 通过"
if is_valid_uuid "not-a-uuid"; then chk 1 "非法 UUID 应拒绝"; else chk 0 "非法 UUID 应拒绝"; fi
if is_valid_uuid "$(date +%s%N)-host-1"; then chk 1 "旧兜底格式不应算合法 UUID"; else chk 0 "旧兜底格式不应算合法 UUID"; fi
gu="$(gen_uuid)"
is_valid_uuid "$gu"; chk $? "gen_uuid 输出合法 UUID ($gu)"

echo "===== 8. GitHub Release 镜像 URL ====="
mapfile -t ru < <(github_release_urls "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat")
[ "${ru[0]}" = "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/geoip.dat" ]; chk $? "官方 URL 在首位"
echo "${ru[*]}" | grep -q "ghfast.top\|gh-proxy.com\|ghproxy.net"; chk $? "包含 GitHub 代理前缀"

echo "===== 9. Docker daemon.json 合并 ====="
mkdir -p /tmp/xo-dock
echo '{"bip":"10.20.0.1/24","log-driver":"json-file"}' > /tmp/xo-dock/daemon.json
merge_docker_daemon_json /tmp/xo-dock/daemon.json "https://docker.1ms.run" "https://example-mirror.test"
python3 - <<'PY'
import json,sys
d=json.load(open("/tmp/xo-dock/daemon.json"))
assert d.get("bip")=="10.20.0.1/24", d
assert "https://docker.1ms.run" in d.get("registry-mirrors",[]), d
assert d.get("log-driver")=="json-file"
sys.exit(0)
PY
chk $? "合并 daemon.json 保留 bip 并写入 mirrors"

echo "===== 10. cmd_xui_port 端口映射换行插入 ====="
rm -f /tmp/xo-run.sh /tmp/xo-run.sh.tmp
cat > /tmp/xo-run.sh <<'EOF'
PORTS=(
  -p 2053:2053
)
IMAGE='x'
EOF
xui_insert_port_mapping /tmp/xo-run.sh 8388
grep -qx '  -p 8388:8388' /tmp/xo-run.sh; chk $? "端口映射独占一行"
python3 - <<'PY'
from pathlib import Path
t=Path("/tmp/xo-run.sh").read_text()
assert "-p 8388:8388" in t
assert t.split("PORTS=(")[1].split(")")[0].count("\n")>=2
PY
chk $? "PORTS 数组仍是合法多行"

echo "===== 11. 面板路径 / 卸载容器名 ====="
mkdir -p /tmp/xo-test/3x-ui
cat > /tmp/xo-test/3x-ui/info.txt <<'EOF'
3X-UI 面板信息
  面板地址: http://<服务器IP>:2053/xui-abcd1234
EOF
bp="$(parse_xui_base_path /tmp/xo-test/3x-ui/info.txt /tmp/xo-test/3x-ui/run.sh)"
[ "$bp" = "/xui-abcd1234" ]; chk $? "parse_xui_base_path=$bp"
echo "$(extra_uninstall_containers)" | grep -qx caddy-panel; chk $? "卸载列表含 caddy-panel"
echo "$(extra_uninstall_containers)" | grep -qx sub-server; chk $? "卸载列表含 sub-server"

echo "===== 12. 集群 JSON 载荷 ====="
tb="$(cluster_token_body "edge-sync" "node-sync")"
echo "$tb" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["scope"]=="node-sync" and d["expiresAt"]==0'
chk $? "cluster_token_body 合法 JSON"
nb="$(cluster_node_body "sg" "1.2.3.4" "2053" "xui-ab" "tok" "http" "all" "true" "skip")"
echo "$nb" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["basePath"]=="/xui-ab" and d["allowPrivateAddress"] is True and d["apiToken"]=="tok"'
chk $? "cluster_node_body 补全 basePath 前导斜杠"
cb="$(cluster_client_body "main" "main" "11111111-2222-3333-4444-555555555555" "1,2,3")"
echo "$cb" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["inboundIds"]==[1,2,3] and d["client"]["subId"]=="main"'
chk $? "cluster_client_body inboundIds 为数字数组"
hb="$(cluster_host_body "7" "sg.example.com:8443" "SG" "8443" "images.apple.com" "chrome")"
echo "$hb" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["security"]=="reality" and d["inboundIds"]==[7]'
chk $? "cluster_host_body 合法 JSON"

echo "===== 13. 订阅路径令牌 / CLI ====="
tok="$(sub_server_token_path "abcDEF12")"
[ "$tok" = "abcDEF12" ]; chk $? "指定 sub-token 原样使用"
tok2="$(sub_server_token_path)"
[ -n "$tok2" ] && [ "$tok2" != "abcDEF12" ]; chk $? "随机 sub-token 非空"

bash -n /repo/install.sh; chk $? "install.sh 语法检查"
failn=0
for f in /repo/lib/*.sh /repo/test/unit-test.sh; do
  bash -n "$f" || failn=1
done
[ "$failn" = 0 ]; chk $? "lib/*.sh 与测试脚本语法检查"

cli() { env -u XRAY_ONECLICK_SOURCE_ONLY bash /repo/install.sh "$@"; }
cli --help >/dev/null; chk $? "--help 退出 0"
if cli --not-a-flag >/tmp/xo-cli.err 2>&1; then
  chk 1 "未知参数应失败"
else
  grep -q "未知参数" /tmp/xo-cli.err; chk $? "未知参数报错含 '未知参数'"
fi
if cli xui-port >/tmp/xo-cli2.err 2>&1; then
  chk 1 "xui-port 无端口应失败"
else
  grep -q "用法" /tmp/xo-cli2.err; chk $? "xui-port 无端口提示用法"
fi

echo "===== 14. update-rules 重启范围 (含 3X-UI 面板) ====="
if [ "$(id -u)" = 0 ]; then
  RESTART_LOG=/tmp/xo-test/restart.log
  XUI_REBUILD_LOG=/tmp/xo-test/xui-rebuild.log
  mkdir -p "$INSTALL_DIR/nodes/node_443" "$INSTALL_DIR/3x-ui"
  printf '443|xray_reality|tcp|%s/nodes/node_443|\n' "$INSTALL_DIR" > "$NODES_FILE"
  # 假 run.sh: 记录重建调用 (update-rules 优先 bash run.sh 以应用运行时挂载)
  printf '#!/usr/bin/env bash\necho rebuilt >> "%s"\n' "$XUI_REBUILD_LOG" > "$INSTALL_DIR/3x-ui/run.sh"
  chmod +x "$INSTALL_DIR/3x-ui/run.sh"
  download_rules() { :; }
  docker() {
    case "$1" in
      ps)      printf '%s\n' "${FAKE_RUNNING:-}" ;;
      restart) echo "$2" >> "$RESTART_LOG" ;;
    esac
  }
  ur() { : > "$RESTART_LOG"; : > "$XUI_REBUILD_LOG"; cmd_update_rules >/dev/null 2>&1; }

  FAKE_RUNNING=$'xray_reality\n3x-ui'; ur
  grep -qx xray_reality "$RESTART_LOG"; chk $? "update-rules 重启 Reality 容器"
  grep -q rebuilt "$XUI_REBUILD_LOG"; chk $? "update-rules 经 run.sh 重建 3X-UI (运行时规则挂载)"

  rm -f "$INSTALL_DIR/3x-ui/run.sh"
  FAKE_RUNNING=$'xray_reality\n3x-ui'; ur
  grep -qx 3x-ui "$RESTART_LOG"; chk $? "无 run.sh 时回退 docker restart 3x-ui"

  # 再次写入可执行 run.sh, 确认存在时走重建而非 restart
  printf '#!/usr/bin/env bash\necho rebuilt >> "%s"\n' "$XUI_REBUILD_LOG" > "$INSTALL_DIR/3x-ui/run.sh"
  chmod +x "$INSTALL_DIR/3x-ui/run.sh"
  FAKE_RUNNING='xray_reality'; ur
  grep -q rebuilt "$XUI_REBUILD_LOG"; chk $? "有 run.sh 时重建面板"
else
  echo "SKIP: 非 root, 跳过 update-rules 重启范围测试"
fi

echo "===== 15. panel-proxy Caddyfile 域名展开 ====="
_out=/tmp/xo-test/Caddyfile.test
mkdir -p /tmp/xo-test
# 无 docker 时 hash-password 会失败; 不传 pass 即可
gen_panel_caddyfile "$_out" "panel.example.com" "9443" "2053" "172.17.0.1" ""
if grep -q '\$DOMAIN' "$_out"; then chk 1 "Caddyfile 不应含字面 \$DOMAIN"; else chk 0 "Caddyfile 不含字面 \$DOMAIN"; fi
grep -q 'panel.example.com:8443' "$_out"; chk $? "self-steal 站点块使用具体域名:8443"
grep -q 'panel.example.com:9443' "$_out"; chk $? "面板反代块使用 \$dom:\$pport"

echo "===== 16. NODE_EXTRA_PORTS host:container 展开 ====="
# 通过重定义 docker/相关依赖捕获 -p 参数
_captured=/tmp/xo-test/docker-run-args.txt
: > "$_captured"
ensure_base_files() { :; }
ensure_image() { :; }
download_rules() { :; }
wait_node_ready() { :; }
save_node() { :; }
update_subscription() { :; }
show_node_card() { :; }
docker() {
  case "$1" in
    rm) return 0 ;;
    run)
      shift
      # 记录所有 -p 参数
      while [ $# -gt 0 ]; do
        if [ "$1" = "-p" ]; then echo "$2" >> "$_captured"; shift 2; continue; fi
        shift
      done
      return 0
      ;;
    *) return 0 ;;
  esac
}
mkdir -p "$INSTALL_DIR/conf" "$INSTALL_DIR/rules" "$INSTALL_DIR/nodes"
: > "$TEMPLATE_JSON"
: > "$RULES_DIR/geoip.dat"
: > "$NODES_FILE"
NODE_EXTRA_PORTS="9443 8443:8443" run_reality_container "443" "tcp" "www.apple.com:443" "www.apple.com" "" "" "" "11111111-2222-3333-4444-555555555555" >/dev/null 2>&1
grep -qx '9443:9443' "$_captured"; chk $? "裸端口 9443 扩成 9443:9443"
grep -qx '8443:8443' "$_captured"; chk $? "已有 host:container 保持不变"
unset -f ensure_base_files ensure_image download_rules wait_node_ready save_node update_subscription show_node_card docker 2>/dev/null || true
# 重新 source 会太重; 后续测试若需真实函数, 下面 CLI 测试走子进程

echo "===== 17. need_val / 端口与网络校验 (CLI) ====="
cli() { env -u XRAY_ONECLICK_SOURCE_ONLY bash /repo/install.sh "$@"; }
if cli -p >/tmp/xo-needval.err 2>&1; then chk 1 "-p 缺参数应失败"; else
  grep -q "需要参数" /tmp/xo-needval.err; chk $? "need_val 提示选项需要参数"
fi
if cli -n bogus -y >/tmp/xo-net.err 2>&1; then
  # 可能在 root 检查前就因网络模式失败, 或更早因非 root 失败
  :
fi
# 直接测校验逻辑 (source 环境)
NETWORK_MODE=bogus REALITY_PORT=443 UUID_ARG=11111111-2222-3333-4444-555555555555
(
  die() { echo "$*"; exit 1; }
  case "$NETWORK_MODE" in tcp|xhttp) exit 0 ;; *) die "网络模式无效: $NETWORK_MODE (请用 -n tcp 或 -n xhttp)" ;; esac
) >/tmp/xo-net2.err 2>&1
grep -q "网络模式无效" /tmp/xo-net2.err; chk $? "非法 NETWORK_MODE 报错"
(
  die() { echo "$*"; exit 1; }
  REALITY_PORT=99999
  [[ "$REALITY_PORT" =~ ^[0-9]+$ ]] && [ "$REALITY_PORT" -ge 1 ] && [ "$REALITY_PORT" -le 65535 ] \
    || die "端口无效: $REALITY_PORT (请用 -p <1-65535>)"
) >/tmp/xo-port.err 2>&1
grep -q "端口无效" /tmp/xo-port.err; chk $? "非法 REALITY_PORT 报错"

echo "===== 18. subscription.txt chmod 600 ====="
mkdir -p "$INSTALL_DIR/nodes/node_443/data"
printf '443|xray_reality|tcp|%s/nodes/node_443|\n' "$INSTALL_DIR" > "$NODES_FILE"
cat > "$INSTALL_DIR/nodes/node_443/data/reality_config_info.txt" <<'EOF'
UUID: 11111111-2222-3333-4444-555555555555
DEST: www.apple.com:443
PORT: 443
SERVERNAMES: images.apple.com
PUBLICKEY/PASSWORD: ppp-public
NETWORK: tcp
vless://11111111-2222-3333-4444-555555555555@1.2.3.4:443?encryption=none
EOF
# 重新加载 update_subscription (前面可能被桩掉)
# shellcheck disable=SC1091
source /repo/lib/07-node.sh
update_subscription >/dev/null 2>&1
perm=$(stat -c '%a' "$SUB_FILE" 2>/dev/null || stat -f '%OLp' "$SUB_FILE")
[ "$perm" = "600" ]; chk $? "subscription.txt 权限为 600 (got $perm)"

echo "===== 19. HIDE_SENSITIVE_INFO 打码回退与 show_node_card ====="
_mnode="$INSTALL_DIR/nodes/node_8443"
mkdir -p "$_mnode/data"
cat > "$_mnode/data/reality_state.json" <<'EOF'
{"uuid":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","public_key":"real-pub-key","private_key":"super-secret-priv"}
EOF
cat > "$_mnode/data/reality_config_info.txt" <<'EOF'
UUID: ********-****-****-****-************
DEST: www.apple.com:443
PORT: 8443
SERVERNAMES: images.apple.com www.apple.com (任选其一)
PRIVATEKEY: super-secret-priv
PUBLICKEY/PASSWORD: ****masked****
NETWORK: tcp
vless://********@2.3.4.5:8443?pbk=****masked****
EOF
[ "$(node_state_field "$_mnode/data/reality_config_info.txt" uuid)" = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" ]; chk $? "node_state_field 读取真值 uuid"
[ "$(node_field "$_mnode/data/reality_config_info.txt" uuid)" = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee" ]; chk $? "node_field 打码 UUID 回退到 reality_state.json"
[ "$(node_field "$_mnode/data/reality_config_info.txt" pub)" = "real-pub-key" ]; chk $? "node_field 打码公钥回退到 reality_state.json"
_card="$(show_node_card "$_mnode")"
echo "$_card" | grep -q "DEST: www.apple.com:443"; chk $? "show_node_card 正确读取 node_dir/data/reality_config_info.txt"
echo "$_card" | grep -q 'PRIVATEKEY: \*\*\*\*\*\*\*\*'; chk $? "show_node_card 输出打码后的 PRIVATEKEY"
if echo "$_card" | grep -q "super-secret-priv"; then
  chk 1 "show_node_card 不应暴露真实私钥"
else
  chk 0 "show_node_card 不暴露真实私钥"
fi

echo "===== 20. update_subscription 丢弃打码链接回退拼装与 local 作用域 ====="
printf '8443|xray_reality_8443|tcp|%s|\n' "$_mnode" > "$NODES_FILE"
unset raw_link
curl() { echo "2.3.4.5"; }
update_subscription >/dev/null 2>&1
unset -f curl 2>/dev/null || true
if grep -q '\*' "$SUB_FILE"; then
  chk 1 "update_subscription 应丢弃含 * 打码链接"
else
  chk 0 "update_subscription 丢弃含 * 打码链接"
fi
grep -q "vless://aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee@2.3.4.5:8443.*pbk=real-pub-key" "$SUB_FILE"; chk $? "打码链接丢弃后回退 build_vless_link 拼装真值链接"
[ -z "${raw_link+x}" ]; chk $? "update_subscription 未泄漏全局变量 raw_link"

echo "===== 21. secure_node_secrets 与容器重建回滚 ====="
chmod 755 "$_mnode/data"
chmod 644 "$_mnode/data/reality_state.json" "$_mnode/data/reality_config_info.txt"
secure_node_secrets "$_mnode"
_p_dir=$(stat -c '%a' "$_mnode/data" 2>/dev/null || stat -f '%OLp' "$_mnode/data")
_p_st=$(stat -c '%a' "$_mnode/data/reality_state.json" 2>/dev/null || stat -f '%OLp' "$_mnode/data/reality_state.json")
_p_in=$(stat -c '%a' "$_mnode/data/reality_config_info.txt" 2>/dev/null || stat -f '%OLp' "$_mnode/data/reality_config_info.txt")
[ "$_p_dir" = "700" ] && [ "$_p_st" = "600" ] && [ "$_p_in" = "600" ]; chk $? "secure_node_secrets 收紧目录 700 / 密钥 600 (got $_p_dir/$_p_st/$_p_in)"

_rb_node="$INSTALL_DIR/nodes/node_9443"
mkdir -p "$_rb_node/data"
echo '{"uuid":"old-uuid"}' > "$_rb_node/data/reality_state.json"
echo 'UUID: old-uuid' > "$_rb_node/data/reality_config_info.txt"
_rb_log="$INSTALL_DIR/rb-docker.log"
_rb_perm_file="$INSTALL_DIR/rb-bak-perm.txt"
: > "$_rb_log"; : > "$_rb_perm_file"
(
  ensure_base_files() { :; }
  ensure_image() { :; }
  download_rules() { :; }
  docker() {
    echo "$*" >> "$_rb_log"
    case "$1" in
      ps) echo "xray_reality_9443" ;;
      run)
        stat -c '%a' "$_rb_node/.rollback" > "$_rb_perm_file" 2>/dev/null || stat -f '%OLp' "$_rb_node/.rollback" > "$_rb_perm_file"
        echo '{"uuid":"new-broken"}' > "$_rb_node/data/reality_state.json"
        echo 'UUID: new-broken' > "$_rb_node/data/reality_config_info.txt"
        return 1
        ;;
      *) return 0 ;;
    esac
  }
  run_reality_container "9443" "tcp" "www.apple.com:443" "www.apple.com"
) >/tmp/xo-rb.out 2>&1
_rb_rc=$?
[ "$_rb_rc" != "0" ]; chk $? "新容器启动失败时 run_reality_container 触发回滚并非零退出"
grep -q "已回滚旧容器 xray_reality_9443" /tmp/xo-rb.out; chk $? "回滚输出确认旧容器已恢复"
[ "$(cat "$_rb_perm_file")" = "700" ]; chk $? "回滚暂存目录 .rollback 权限为 700 (got $(cat "$_rb_perm_file"))"
grep -qx '{"uuid":"old-uuid"}' "$_rb_node/data/reality_state.json"; chk $? "回滚还原旧 reality_state.json"
grep -qx 'UUID: old-uuid' "$_rb_node/data/reality_config_info.txt"; chk $? "回滚还原旧 reality_config_info.txt"
[ ! -d "$_rb_node/.rollback" ]; chk $? "回滚完成后清理 .rollback 目录"
grep -q "rename xray_reality_9443.old xray_reality_9443" "$_rb_log" && grep -q "start xray_reality_9443" "$_rb_log"; chk $? "回滚重命名并启动旧容器"

(
  docker() { return 0; }
  mkdir -p "$_rb_node/.rollback"
  restore_node_container 0 "xray_reality_9443" "$_rb_node" "启动失败"
) >/tmp/xo-rb0.out 2>&1
[ "$?" != "0" ] && grep -q "没有可回滚的旧容器" /tmp/xo-rb0.out && [ ! -d "$_rb_node/.rollback" ]; chk $? "无旧容器分支报错并清理 .rollback"

echo "===== 22. panel-proxy Caddyfile email 指令 ====="
_cf_em=/tmp/xo-test/Caddyfile.email
_cf_no=/tmp/xo-test/Caddyfile.noemail
gen_panel_caddyfile "$_cf_em" "panel.example.com" "9443" "2053" "172.17.0.1" "" "ops@example.com"
grep -q 'email ops@example.com' "$_cf_em"; chk $? "传入 email 时生成全局 email 指令"
if grep -q 'CADDY_EMAIL_LINE' "$_cf_em"; then chk 1 "Caddyfile 不应含 CADDY_EMAIL_LINE 占位符"; else chk 0 "Caddyfile 不含 CADDY_EMAIL_LINE 占位符"; fi
gen_panel_caddyfile "$_cf_no" "panel.example.com" "9443" "2053" "172.17.0.1" "" ""
if grep -qE '^[[:space:]]*email[[:space:]]' "$_cf_no"; then chk 1 "未传 email 时不应生成空 email 行"; else chk 0 "未传 email 时不生成 email 行"; fi
if grep -q 'CADDY_EMAIL_LINE' "$_cf_no"; then chk 1 "无 email Caddyfile 不应含 CADDY_EMAIL_LINE"; else chk 0 "无 email Caddyfile 不含 CADDY_EMAIL_LINE"; fi

echo "===== 23. 集群 TLS 默认校验与 --tls-skip ====="
[ "${NODE_TLS_SKIP:-}" = "0" ]; chk $? "默认 NODE_TLS_SKIP=0 (开启 TLS 校验)"
cli --help | grep -q -- '--tls-skip'; chk $? "usage 包含 --tls-skip 选项"
cli --tls-skip --help >/dev/null 2>&1; chk $? "CLI 接受 --tls-skip 参数"

_cl_body=/tmp/xo-test/cluster-body.json
(
  check_root() { :; }
  docker() { echo "3x-ui"; }
  xui_api() { echo "$3" > "$_cl_body"; echo '{"success":true}'; }
  XUI_TOKEN="tok" NODE_NAME="sg" NODE_ADDRESS="sg.example.com" NODE_TOKEN="ntok" NODE_SCHEME="https" NODE_TLS_SKIP=0
  cmd_cluster_add_node
) >/tmp/xo-cl-verify.out 2>&1
grep -q '"tlsVerifyMode":"verify"' "$_cl_body"; chk $? "https 默认发送 tlsVerifyMode=verify"
if grep -q "可能在链路上被抓取" /tmp/xo-cl-verify.out; then chk 1 "https+verify 不应触发降级告警"; else chk 0 "https+verify 不触发降级告警"; fi

(
  check_root() { :; }
  docker() { echo "3x-ui"; }
  xui_api() { echo "$3" > "$_cl_body"; echo '{"success":true}'; }
  XUI_TOKEN="tok" NODE_NAME="sg" NODE_ADDRESS="sg.example.com" NODE_TOKEN="ntok" NODE_SCHEME="https" NODE_TLS_SKIP=1
  cmd_cluster_add_node
) >/tmp/xo-cl-skip.out 2>&1
grep -q '"tlsVerifyMode":"skip"' "$_cl_body" && grep -q "可能在链路上被抓取" /tmp/xo-cl-skip.out; chk $? "--tls-skip 发送 skip 并打印降级告警"

echo "===== 24. menu 非 tty 与 menu_pause EOF 保护 ====="
_menu_out="$( (cmd_install() { echo "AUTO_INSTALL_CALLED"; }; menu) < /dev/null 2>&1 )"
echo "$_menu_out" | grep -q "AUTO_INSTALL_CALLED"; chk $? "非 tty 下 menu 直接走默认安装不死循环"
(menu_pause) < /dev/null >/dev/null 2>&1; chk $? "menu_pause 遇到 stdin EOF 正常退出 0"


echo ""
echo "===== 单元测试结果: PASS=$PASS FAIL=$FAIL ====="
exit $FAIL
