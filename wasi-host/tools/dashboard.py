#!/usr/bin/env python3
"""
wasi-host DHT 仪表盘 — 只读 web 监控服务（MVP 方案 A）

数据通路：
  1. 通过本机 UDP 20810 control channel 调 node_diagnose → 拿 connected peers
  2. 对每个 peer_id 调 dht_get("node:<peer_id>") → 拿节点 status JSON
  3. 渲染 HTML / 返回 JSON

无依赖：纯 Python 标准库。
部署：外2 上 `python3 dashboard.py`，监听 0.0.0.0:20888
"""
import json
import socket
import time
import threading
from http.server import HTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse

# ── 配置 ──
CONTROL_HOST = "127.0.0.1"
CONTROL_PORT = 20810
HTTP_HOST = "0.0.0.0"
HTTP_PORT = 20888
REFRESH_INTERVAL = 10  # 秒

# ── 全局缓存 ──
cache = {
    "nodes": [],          # [{peer_id, management_id, routing_peers, ...}]
    "updated_at": 0,
    "error": None,
}
cache_lock = threading.Lock()


def udp_action(action, params, timeout=8):
    """通过 control channel UDP 发命令"""
    payload = json.dumps({"control": {action: params or {}}}).encode("utf-8")
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(timeout)
    try:
        s.sendto(payload, (CONTROL_HOST, CONTROL_PORT))
        data, _ = s.recvfrom(65536)
        return json.loads(data.decode("utf-8", errors="replace"))
    finally:
        s.close()


def discover_nodes():
    """从 diagnose 拿 connected_peer_ids，逐个 GET status"""
    nodes = []

    # 1. diagnose 拿 connected peers 列表
    diag = udp_action("node_diagnose", {}, timeout=10)
    if not diag.get("ok"):
        raise RuntimeError(f"diagnose 失败: {diag.get('error', 'unknown')}")

    diag_data = diag.get("diagnose", diag)
    network = diag_data.get("network", {})
    peer_ids = network.get("connected_peer_ids", [])

    # 也把自己加进来
    my_peer = diag_data.get("peer_id")
    if my_peer and my_peer not in peer_ids:
        peer_ids.insert(0, my_peer)

    # 2. 对每个 peer 调 dht_get("node:<peer_id>")
    for pid in peer_ids:
        if not pid:
            continue
        try:
            r = udp_action("dht_get", {"key": f"node:{pid}"}, timeout=12)
            if r.get("found"):
                val = json.loads(r["value"])
                val["status"] = "online"
                val["stale"] = (time.time() - val.get("ts", 0)) > 120
                nodes.append(val)
            else:
                nodes.append({
                    "peer_id": pid,
                    "status": "no_status",
                    "stale": True,
                    "routing_peers": None,
                    "connected_peers": None,
                    "store_count": None,
                })
        except Exception as e:
            nodes.append({
                "peer_id": pid,
                "status": f"error: {e}",
                "stale": True,
            })

    return nodes


def refresh_loop():
    """后台线程：定期刷新缓存"""
    global cache
    while True:
        try:
            nodes = discover_nodes()
            with cache_lock:
                cache["nodes"] = nodes
                cache["updated_at"] = time.time()
                cache["error"] = None
        except Exception as e:
            with cache_lock:
                cache["error"] = str(e)
        time.sleep(REFRESH_INTERVAL)


# ── HTML 模板（GitHub Dark 风格）──
HTML_TEMPLATE = """<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>wasi-host DHT 仪表盘</title>
<style>
* { margin: 0; padding: 0; box-sizing: border-box; }
body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, sans-serif; background: #0d1117; color: #c9d1d9; padding: 20px; }
h1 { color: #58a6ff; margin-bottom: 20px; font-size: 24px; }
h2 { color: #8b949e; font-size: 16px; margin: 16px 0 8px; border-bottom: 1px solid #21262d; padding-bottom: 4px; }
.stats { display: flex; gap: 16px; flex-wrap: wrap; margin-bottom: 16px; }
.stat-card { background: #161b22; border: 1px solid #30363d; border-radius: 6px; padding: 12px 20px; min-width: 120px; }
.stat-card .value { font-size: 28px; font-weight: 600; color: #58a6ff; }
.stat-card .label { font-size: 12px; color: #8b949e; margin-top: 4px; }
table { width: 100%; border-collapse: collapse; background: #161b22; border: 1px solid #30363d; border-radius: 6px; }
th { text-align: left; padding: 8px 12px; border-bottom: 1px solid #30363d; color: #8b949e; font-size: 12px; text-transform: uppercase; }
td { padding: 8px 12px; border-bottom: 1px solid #21262d; font-size: 13px; font-family: 'SFMono-Regular', Consolas, monospace; }
tr:hover { background: #1c2128; }
.peer-id { color: #7ee787; font-size: 11px; }
.status-ok { color: #3fb950; }
.status-warn { color: #d29922; }
.status-err { color: #f85149; }
.time { color: #8b949e; }
.refresh-bar { display: flex; justify-content: space-between; align-items: center; margin-bottom: 12px; }
.refresh-btn { background: #21262d; border: 1px solid #30363d; color: #c9d1d9; padding: 4px 12px; border-radius: 6px; cursor: pointer; font-size: 12px; }
.refresh-btn:hover { background: #30363d; }
.error-banner { background: #3d1418; border: 1px solid #f85149; color: #f85149; padding: 8px 16px; border-radius: 6px; margin-bottom: 12px; font-size: 13px; }
</style>
</head>
<body>

<h1>⚡ wasi-host DHT 仪表盘</h1>

<div class="refresh-bar">
  <span class="time" id="update-time">加载中...</span>
  <div>
    <span class="time" style="margin-right:8px">自动刷新 __REFRESH_INTERVAL__s</span>
    <button class="refresh-btn" onclick="fetchData()">立即刷新</button>
  </div>
</div>

<div id="error-banner"></div>

<div class="stats">
  <div class="stat-card"><div class="value" id="stat-nodes">-</div><div class="label">节点总数</div></div>
  <div class="stat-card"><div class="value" id="stat-online">-</div><div class="label">在线（有 status）</div></div>
  <div class="stat-card"><div class="value" id="stat-stale">-</div><div class="label">过期（>2min 未更新）</div></div>
  <div class="stat-card"><div class="value" id="stat-peers">-</div><div class="label">总 routing_peers</div></div>
</div>

<h2>节点列表</h2>
<table>
  <thead>
    <tr>
      <th>状态</th>
      <th>Peer ID</th>
      <th>routing_peers</th>
      <th>connected</th>
      <th>store</th>
      <th>autonat</th>
      <th>最后更新</th>
    </tr>
  </thead>
  <tbody id="nodes-tbody">
    <tr><td colspan="7" style="text-align:center;color:#8b949e">加载中...</td></tr>
  </tbody>
</table>

<script>
async function fetchData() {
  try {
    const r = await fetch('api/nodes');
    const d = await r.json();
    document.getElementById('update-time').textContent = '更新于 ' + new Date(d.updated_at * 1000).toLocaleTimeString();

    // 错误横幅
    const errBanner = document.getElementById('error-banner');
    if (d.error) {
      errBanner.innerHTML = '<div class="error-banner">⚠ ' + d.error + '</div>';
    } else {
      errBanner.innerHTML = '';
    }

    // 统计
    const nodes = d.nodes || [];
    document.getElementById('stat-nodes').textContent = nodes.length;
    document.getElementById('stat-online').textContent = nodes.filter(n => n.status === 'online').length;
    document.getElementById('stat-stale').textContent = nodes.filter(n => n.stale).length;
    const totalPeers = nodes.reduce((s, n) => s + (n.routing_peers || 0), 0);
    document.getElementById('stat-peers').textContent = totalPeers;

    // 节点表
    const tbody = document.getElementById('nodes-tbody');
    if (nodes.length === 0) {
      tbody.innerHTML = '<tr><td colspan="7" style="text-align:center;color:#8b949e">无数据</td></tr>';
      return;
    }
    tbody.innerHTML = nodes.map(n => {
      const statusClass = n.status === 'online' && !n.stale ? 'status-ok'
                       : n.stale ? 'status-warn' : 'status-err';
      const statusText = n.status === 'online' && !n.stale ? '● online'
                       : n.stale ? '○ stale' : n.status;
      const pid = (n.peer_id || '').slice(-20);
      const ts = n.ts ? new Date(n.ts * 1000).toLocaleTimeString() : '-';
      return `<tr>
        <td class="${statusClass}">${statusText}</td>
        <td class="peer-id">...${pid}</td>
        <td>${n.routing_peers ?? '-'}</td>
        <td>${n.connected_peers ?? '-'}</td>
        <td>${n.store_count ?? '-'}</td>
        <td>${n.autonat ?? '-'}</td>
        <td class="time">${ts}</td>
      </tr>`;
    }).join('');
  } catch (e) {
    document.getElementById('error-banner').innerHTML = '<div class="error-banner">⚠ fetch 失败: ' + e.message + '</div>';
  }
}
fetchData();
setInterval(fetchData, __REFRESH_INTERVAL__ * 1000);
</script>
</body>
</html>
"""


class DashboardHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        path = urlparse(self.path).path

        if path == "/api/nodes":
            self.send_json({
                "nodes": cache["nodes"],
                "updated_at": cache["updated_at"],
                "error": cache["error"],
            })
        elif path == "/":
            html = HTML_TEMPLATE.replace("__REFRESH_INTERVAL__", str(REFRESH_INTERVAL))
            self.send_html(html)
        else:
            self.send_json({"error": "not found"}, status=404)

    def send_json(self, data, status=200):
        body = json.dumps(data, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def send_html(self, html, status=200):
        body = html.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        # 静默默认日志（避免刷屏）
        pass


def main():
    print(f"[dashboard] 启动中... control={CONTROL_HOST}:{CONTROL_PORT}  http={HTTP_HOST}:{HTTP_PORT}")

    # 启动后台刷新线程
    t = threading.Thread(target=refresh_loop, daemon=True)
    t.start()
    print(f"[dashboard] 后台刷新线程已启动（{REFRESH_INTERVAL}s 间隔）")

    # 启动 HTTP 服务
    server = HTTPServer((HTTP_HOST, HTTP_PORT), DashboardHandler)
    print(f"[dashboard] 监听 http://{HTTP_HOST}:{HTTP_PORT}/")
    print(f"[dashboard] JSON API: http://{HTTP_HOST}:{HTTP_PORT}/api/nodes")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\n[dashboard] 退出")
        server.shutdown()


if __name__ == "__main__":
    main()
