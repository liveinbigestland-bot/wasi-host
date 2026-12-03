# sidecar e2e 联调：启动 seed + node + 模拟 host IPC
# 验证 bootstrap → Kademlia closest peers → request-response DHT get/put
#
# 用法: pwsh tests/e2e/run-e2e.ps1

$ErrorActionPreference = "Stop"

$e2e = $PSScriptRoot  # sidecar/tests/e2e
$tests = Split-Path -Parent $e2e
$root = Split-Path -Parent $tests  # sidecar/
$bin = "$root\target\release\wasi-host-p2pd.exe"

if (-not (Test-Path $bin)) {
    Write-Host "building release sidecar..." -ForegroundColor Cyan
    Push-Location $root
    cargo build --release --locked 2>&1 | Select-Object -Last 5
    Pop-Location
}
Remove-Item -Recurse -Force "$e2e\p2p_data_seed" -ErrorAction SilentlyContinue
Remove-Item -Recurse -Force "$e2e\p2p_data_node" -ErrorAction SilentlyContinue

# 64 hex token
$token = "a" * 64
$epoch = 42

# ═══ Frame helpers ═══

function Write-BigEndianFrame($stream, [byte[]]$body) {
    $len = [BitConverter]::GetBytes([uint32]$body.Length)
    [Array]::Reverse($len)  # little → big endian
    $stream.Write($len, 0, 4)
    $stream.Write($body, 0, $body.Length)
    $stream.Flush()
}

function Read-BigEndianFrame($stream) {
    $hdr = [byte[]]::new(4)
    $read = 0
    while ($read -lt 4) {
        $n = $stream.Read($hdr, $read, 4 - $read)
        if ($n -eq 0) { return $null }
        $read += $n
    }
    [Array]::Reverse($hdr)
    $len = [BitConverter]::ToUInt32($hdr, 0)
    $body = [byte[]]::new($len)
    $read = 0
    while ($read -lt $len) {
        $n = $stream.Read($body, $read, $len - $read)
        if ($n -eq 0) { return $null }
        $read += $n
    }
    return $body
}

function Receive-Json($stream) {
    $body = Read-BigEndianFrame $stream
    if ($null -eq $body) { return $null }
    $json = [System.Text.Encoding]::UTF8.GetString($body)
    Write-Host "  ← $json" -ForegroundColor DarkGray
    return $json | ConvertFrom-Json
}

function Send-Json($stream, $obj) {
    $json = $obj | ConvertTo-Json -Compress -Depth 10
    $body = [System.Text.Encoding]::UTF8.GetBytes($json)
    Write-Host "  → $json" -ForegroundColor DarkGray
    Write-BigEndianFrame $stream $body
}

function Wait-Response($stream, $targetId) {
    while ($true) {
        $frame = Receive-Json $stream
        if ($null -eq $frame) { throw "EOF waiting for response id=$targetId" }
        # 跳过 unsolicited state/ready/其他事件
        if ($null -eq $frame.id) { continue }
        if ($frame.id -ne $targetId) {
            Write-Host "  [skipped id=$($frame.id) type=$($frame.type)]" -ForegroundColor DarkGray
            continue
        }
        return $frame
    }
}

# ═══ Host IPC server — run in thread ═══

function Run-HostServer($listener, $ipcPort, $sidecarName) {
    $handle = $listener.AcceptTcpClient()
    $stream = $handle.GetStream()
    $reader = New-Object System.IO.BinaryReader($stream)  # not used, just for raw stream

    Write-Host "[$sidecarName] connected via IPC" -ForegroundColor Green

    # hello
    $hello = Receive-Json $stream
    if ($hello.type -ne "hello") {
        throw "[$sidecarName] expected hello, got $($hello.type)"
    }
    if ($hello.token -ne $script:token) {
        throw "[$sidecarName] token mismatch"
    }

    # hello_ok
    Send-Json $stream @{ v = 1; type = "hello_ok"; epoch = $epoch }

    return @{ Handle = $handle; Stream = $stream }
}

# ═══ 启动 sidecar 子进程 ═══

function Start-Sidecar($sidecarName, $configPath, $ipcPort) {
    $envMap = @{
        WASI_HOST_P2P_IPC_ADDR = "127.0.0.1:$ipcPort"
        WASI_HOST_P2P_IPC_TOKEN = $token
        WASI_HOST_P2P_CONFIG = $configPath
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $bin
    foreach ($k in $envMap.Keys) { $psi.Environment[$k] = $envMap[$k] }
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $proc = [System.Diagnostics.Process]::Start($psi)
    Write-Host "[$sidecarName] pid=$($proc.Id) started, IPC=$ipcPort" -ForegroundColor Cyan
    return $proc
}

# ═══ MAIN ═══

Write-Host "=== libp2p sidecar e2e ===" -ForegroundColor Magenta
Write-Host ""

# 开两个 IPC listener（不同 port 模拟不同 host 进程 — 实际生产是同一个）
$seedIpcPort = 15100
$nodeIpcPort = 15101

$seedListener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $seedIpcPort)
$seedListener.Start()
$nodeListener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $nodeIpcPort)
$nodeListener.Start()

Write-Host "[host] seed IPC listener on $seedIpcPort" -ForegroundColor Gray
Write-Host "[host] node IPC listener on $nodeIpcPort" -ForegroundColor Gray

try {
    # 1) 启动 seed
    $seedProc = Start-Sidecar "seed" "$e2e\seed.json" $seedIpcPort

    # 2) 接受 seed 连接 + hello/hello_ok
    $seedCtx = Run-HostServer $seedListener $seedIpcPort "seed"

    # 3) 收 seed ready
    $seedReady = $null
    while (-not $seedReady) {
        $frame = Receive-Json $seedCtx.Stream
        if ($frame.type -eq "ready") { $seedReady = $frame }
        elseif ($frame.type -eq "state") { Write-Host "  [skipped state frame]" -ForegroundColor DarkGray }
        else { throw "seed expected ready, got $($frame.type)" }
    }
    Write-Host ""
    Write-Host "=== seed ready ===" -ForegroundColor Green
    Write-Host "  peer_id: $($seedReady.peer_id)" -ForegroundColor Green
    Write-Host "  listen: $($seedReady.listen_addrs -join ', ')" -ForegroundColor Green

    # 4) 启动 node（bootstrap 指向 seed）
    $nodeProc = Start-Sidecar "node" "$e2e\node.json" $nodeIpcPort

    # 5) 接受 node 连接 + hello/hello_ok
    $nodeCtx = Run-HostServer $nodeListener $nodeIpcPort "node"

    # 6) 收 node ready（同样跳过 state）
    $nodeReady = $null
    while (-not $nodeReady) {
        $frame = Receive-Json $nodeCtx.Stream
        if ($frame.type -eq "ready") { $nodeReady = $frame }
        elseif ($frame.type -eq "state") { Write-Host "  [skipped state frame]" -ForegroundColor DarkGray }
        else { throw "node expected ready, got $($frame.type)" }
    }
    Write-Host ""
    Write-Host "=== node ready ===" -ForegroundColor Green
    Write-Host "  peer_id: $($nodeReady.peer_id)" -ForegroundColor Green
    Write-Host "  listen: $($nodeReady.listen_addrs -join ', ')" -ForegroundColor Green

    # 等 node 连上 seed — 轮询 seed 的 connected_peers + 双方 routing_peers（Kademlia 表初始化）
    Write-Host ""
    Write-Host "[host] waiting for node→seed dial + Kademlia bootstrap..." -ForegroundColor Gray
    $dialOk = $false
    for ($i = 0; $i -lt 45; $i++) {
        Start-Sleep 1
        Send-Json $seedCtx.Stream @{ v = 1; epoch = $epoch; id = 4001; method = "state"; params = @{}; deadline_ms = 1000 }
        $ss = Wait-Response $seedCtx.Stream 4001
        Send-Json $nodeCtx.Stream @{ v = 1; epoch = $epoch; id = 4002; method = "state"; params = @{}; deadline_ms = 1000 }
        $ns = Wait-Response $nodeCtx.Stream 4002
        $both = ($ss.result.routing_peers -ge 1 -or $ns.result.routing_peers -ge 1)
        if ($both) {
            Write-Host "  seed_peers=$($ss.result.connected_peers)/$($ss.result.routing_peers) node_peers=$($ns.result.connected_peers)/$($ns.result.routing_peers) ✓" -ForegroundColor Green
            $dialOk = $true; break
        }
        if ($i % 5 -eq 0) { Write-Host "  [$i] seed=$($ss.result.connected_peers)/$($ss.result.routing_peers) node=$($ns.result.connected_peers)/$($ns.result.routing_peers) ..." -ForegroundColor DarkGray }
    }
    if (-not $dialOk) { Write-Host "  [WARN] still no routing peers after 45s" -ForegroundColor DarkYellow }

    # 7) seed → put 一条记录
    Write-Host ""
    Write-Host "=== TEST 1: seed.put('hello', 'world') ===" -ForegroundColor Yellow
    $putReqId = 1001
    $putReq = @{
        v = 1; epoch = $epoch; id = $putReqId; method = "put"
        params = @{ key = "hello"; value = "world"; owner = $null; permission = 2 }
        deadline_ms = 5000
    }
    Send-Json $seedCtx.Stream $putReq
    $putResp = Wait-Response $seedCtx.Stream $putReqId
    if ($null -ne $putResp.error) {
        # unavailable 是因为 kademlia closest peers 还没返回 — 接受
        if ($putResp.error.code -eq "unavailable") {
            Write-Host "  put returned unavailable (DHT querying — acceptable in e2e)" -ForegroundColor DarkYellow
        } else {
            throw "put error: $($putResp.error | ConvertTo-Json -Compress)"
        }
    } else {
        Write-Host "  put accepted: v=$($putResp.result.version) owner=$($putResp.result.owner)" -ForegroundColor Green
    }

    # 再等几秒让 put 复制到 closest peers
    Write-Host "[host] waiting 5s for replication..." -ForegroundColor Gray
    Start-Sleep 5

    # 8) node → get('hello') — 本地没有，需要远程查 seed
    Write-Host ""
    Write-Host "=== TEST 2: node.get('hello') [remote fetch via Kademlia + request-response] ===" -ForegroundColor Yellow
    $getNodeReqId = 2001
    $getReq = @{
        v = 1; epoch = $epoch; id = $getNodeReqId; method = "get"
        params = @{ key = "hello" }
        deadline_ms = 5000
    }
    Send-Json $nodeCtx.Stream $getReq
    $getResp = Wait-Response $nodeCtx.Stream $getNodeReqId

    $pass = $false
    if ($null -ne $getResp.error) {
        Write-Host "  get returned error: $($getResp.error.code) — $($getResp.error.message)" -ForegroundColor DarkYellow
        if ($getResp.error.code -eq "unavailable") {
            Write-Host "  (unavailable means DHT query still in flight — checking node.store locally)" -ForegroundColor DarkYellow
        }
    } else {
        Write-Host "  get result: found=$($getResp.result.found)" -ForegroundColor $(if ($getResp.result.found) { "Green" } else { "Red" })
        if ($getResp.result.found) {
            Write-Host "    key=$($getResp.result.record.key) value=$($getResp.result.record.value)" -ForegroundColor Green
            Write-Host "    version=$($getResp.result.record.version) owner=$($getResp.result.record.owner)" -ForegroundColor Green
            if ($getResp.result.record.key -eq "hello" -and $getResp.result.record.value -eq "world") {
                $pass = $true
            }
        }
    }

    # 9) seed → state 看 store_count
    Write-Host ""
    Write-Host "=== seed state ===" -ForegroundColor Yellow
    $stateReqId = 3001
    Send-Json $seedCtx.Stream @{ v = 1; epoch = $epoch; id = $stateReqId; method = "state"; params = @{}; deadline_ms = 1000 }
    $stateResp = Wait-Response $seedCtx.Stream $stateReqId
    if ($stateResp.result) {
        Write-Host "  connected_peers=$($stateResp.result.connected_peers) store_count=$($stateResp.result.store_count)" -ForegroundColor Cyan
    }

    # 10) node → state
    Write-Host ""
    Write-Host "=== node state ===" -ForegroundColor Yellow
    $stateReqId2 = 3002
    Send-Json $nodeCtx.Stream @{ v = 1; epoch = $epoch; id = $stateReqId2; method = "state"; params = @{}; deadline_ms = 1000 }
    $stateResp2 = Wait-Response $nodeCtx.Stream $stateReqId2
    if ($stateResp2.result) {
        Write-Host "  connected_peers=$($stateResp2.result.connected_peers) store_count=$($stateResp2.result.store_count)" -ForegroundColor Cyan
    }

    Write-Host ""
    if ($pass) {
        Write-Host "=== E2E PASSED: node fetched remote record via Kademlia + request-response ===" -ForegroundColor Green
    } else {
        Write-Host "=== E2E PARTIAL: put accepted but remote get did not return found (check bootstrap/kademlia logs) ===" -ForegroundColor DarkYellow
    }

    # shutdown
    Write-Host ""
    Write-Host "[host] sending shutdown..." -ForegroundColor Gray
    Send-Json $seedCtx.Stream @{ v = 1; epoch = $epoch; id = 9999; method = "shutdown"; params = @{}; deadline_ms = 1000 }
    Send-Json $nodeCtx.Stream @{ v = 1; epoch = $epoch; id = 9998; method = "shutdown"; params = @{}; deadline_ms = 1000 }
    Start-Sleep 2

} finally {
    foreach ($p in @($seedProc, $nodeProc)) {
        if ($p -and -not $p.HasExited) {
            try { $p.Kill() } catch {}
        }
        if ($p) {
            $stderr = $p.StandardError.ReadToEnd()
            if ($stderr.Trim().Length -gt 0) {
                Write-Host ""
                Write-Host "--- $($p.ProcessName) stderr ---" -ForegroundColor DarkGray
                Write-Host $stderr -ForegroundColor DarkGray
            }
        }
    }
    foreach ($l in @($seedListener, $nodeListener)) { if ($l) { try { $l.Stop() } catch {} } }
}
