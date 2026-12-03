$script:GiteaAdminUsername = 'agent-admin'
$script:GiteaAdminEmail = 'agent-admin@localhost.invalid'
$script:GiteaRepositoryName = 'metrics'
$script:GiteaDefaultBranch = 'main'
$script:GiteaTokenName = 'agent-platform-initialize'
$script:GiteaSshKeyTitle = 'agent-metrics-git'
$script:GiteaApiPrefix = '/api/v1'
$script:GiteaHostKeyPath = '/var/lib/gitea/ssh/gitea.rsa.pub'
$script:GiteaAdminPassword = $null
$script:GiteaActiveTokenName = $null

# 统一执行外部命令并保留其输出；错误消息不回显参数，避免密码或 Token 泄漏。
function Invoke-Checked([string] $Program, [string[]] $Arguments) {
    $output = & $Program @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "命令执行失败：$Program`n$($output | Out-String)"
    }
    return $output
}

# Gitea 启动时会短暂接受 TCP 后主动断开，因此健康探测把网络异常视为可重试状态。
function Wait-GiteaHealthy([string] $BaseUri, [int] $TimeoutSeconds = 120) {
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        try {
            $response = Invoke-WebRequest -Uri "$BaseUri/api/healthz" -TimeoutSec 3 -ErrorAction Stop
            if ($response.StatusCode -eq 200) { return }
        } catch {
            # 启动窗口内的连接失败和非 200 响应均由截止时间统一处理。
        }
        Start-Sleep -Seconds 1
    } while ([DateTime]::UtcNow -lt $deadline)

    throw "Gitea 未在 $TimeoutSeconds 秒内通过健康检查：$BaseUri"
}

# 管理员只在缺失时创建；同名但邮箱或管理员权限不符时停止，绝不覆盖既有账户。
function Ensure-GiteaAdmin([string] $Container, [SecureString] $Password) {
    $script:GiteaAdminPassword = $Password
    $users = (Invoke-Checked docker @('exec', $Container, 'gitea', 'admin', 'user', 'list')) -join "`n"
    $userPattern = "(?m)^\s*\d+\s+$([Regex]::Escape($script:GiteaAdminUsername))\s+(\S+)\s+\S+\s+(\S+)\s+"
    $match = [Regex]::Match($users, $userPattern)
    if ($match.Success) {
        if ($match.Groups[1].Value -ne $script:GiteaAdminEmail -or $match.Groups[2].Value -ne 'true') {
            throw "Gitea 同名用户与预期管理员配置不一致：$($script:GiteaAdminUsername)"
        }
        return
    }

    $pointer = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Password)
    try {
        $plainPassword = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($pointer)
        Invoke-Checked docker @(
            'exec', $Container, 'gitea', 'admin', 'user', 'create',
            '--username', $script:GiteaAdminUsername,
            '--password', $plainPassword,
            '--email', $script:GiteaAdminEmail,
            '--admin', '--must-change-password=false'
        ) | Out-Null
    } finally {
        if ($pointer -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($pointer)
        }
        $plainPassword = $null
    }
}

# 已有管理员必须先用本次输入的密码通过本机 API 验证，避免创建无法撤销的临时 Token。
function Assert-GiteaAdminCredential([string] $BaseUri) {
    if (!$script:GiteaAdminPassword) { throw '缺少 Gitea 管理员密码' }
    $credential = [PSCredential]::new($script:GiteaAdminUsername, $script:GiteaAdminPassword)
    try {
        $response = Invoke-WebRequest -Uri "$BaseUri$script:GiteaApiPrefix/user" -Method GET `
            -Authentication Basic -Credential $credential -AllowUnencryptedAuthentication `
            -SkipHttpErrorCheck -TimeoutSec 5 -ErrorAction Stop
    } catch {
        throw "Gitea 管理员凭据验证请求失败：$($_.Exception.Message)"
    } finally {
        $credential = $null
    }
    if ($response.StatusCode -ne 200) {
        throw "Gitea 管理员密码验证失败，状态码：$($response.StatusCode)"
    }
}

# Token 仅通过函数返回给当前调用栈；随机后缀避免异常中断遗留的同名 Token 阻塞重试。
function New-GiteaAccessToken([string] $Container) {
    $script:GiteaActiveTokenName = "$script:GiteaTokenName-$([Guid]::NewGuid().ToString('N'))"
    $output = Invoke-Checked docker @(
        'exec', $Container, 'gitea', 'admin', 'user', 'generate-access-token',
        '--username', $script:GiteaAdminUsername,
        '--token-name', $script:GiteaActiveTokenName,
        '--scopes', 'write:repository,write:user',
        '--raw'
    )
    return (($output -join "`n").Trim())
}

# HTTP 封装只返回状态码和解析结果；异常中不包含 Authorization Header 或 Token。
function Invoke-GiteaApi(
    [string] $Method,
    [string] $BaseUri,
    [string] $Path,
    [string] $Token,
    [hashtable] $Body
) {
    $parameters = @{
        Uri = "$BaseUri$script:GiteaApiPrefix$Path"
        Method = $Method
        Headers = @{ Authorization = "token $Token" }
        SkipHttpErrorCheck = $true
        ErrorAction = 'Stop'
    }
    if ($Body) {
        $parameters.ContentType = 'application/json'
        $parameters.Body = $Body | ConvertTo-Json -Depth 10 -Compress
    }

    try {
        $response = Invoke-WebRequest @parameters
    } catch {
        throw "Gitea API 请求失败：$Method $Path；$($_.Exception.Message)"
    }

    $data = $null
    if ($response.Content) {
        try { $data = $response.Content | ConvertFrom-Json } catch { $data = $response.Content }
    }
    return [PSCustomObject]@{ StatusCode = [int] $response.StatusCode; Data = $data }
}

# 仓库仅在 404 时创建；已有仓库必须仍为私有且默认分支为 main。
function Ensure-GiteaRepository([string] $BaseUri, [string] $Token) {
    $path = "/repos/$script:GiteaAdminUsername/$script:GiteaRepositoryName"
    $response = Invoke-GiteaApi 'GET' $BaseUri $path $Token $null
    if ($response.StatusCode -eq 404) {
        $response = Invoke-GiteaApi 'POST' $BaseUri '/user/repos' $Token @{
            name = $script:GiteaRepositoryName
            private = $true
            auto_init = $true
            default_branch = $script:GiteaDefaultBranch
        }
        if ($response.StatusCode -ne 201) { throw "创建 Gitea 仓库失败，状态码：$($response.StatusCode)" }
    } elseif ($response.StatusCode -ne 200) {
        throw "读取 Gitea 仓库失败，状态码：$($response.StatusCode)"
    }

    if (!$response.Data.private -or $response.Data.default_branch -ne $script:GiteaDefaultBranch) {
        throw 'Gitea 同名仓库不是预期的私有 main 仓库'
    }
}

# 用户显式启用分支接线时替换旧发布通知；其他用途 Webhook 保留，重复目标停用。
# 只停用本链路已知发布通知；保留其他用途hook，不再创建新的发布者。
function Disable-MetricsPublishingWebhooks([string] $BaseUri, [string] $Token) {
    $path = "/repos/$script:GiteaAdminUsername/$script:GiteaRepositoryName/hooks"
    $response = Invoke-GiteaApi 'GET' $BaseUri "$path`?limit=50" $Token $null
    if ($response.StatusCode -ne 200 -or @($response.Data).Count -ge 50) { throw 'hooks 列举失败或超限，拒绝部分迁移' }
    foreach ($hook in @($response.Data)) {
        $hookUri=$null
        if (![Uri]::TryCreate($hook.config.url,[UriKind]::Absolute,[ref]$hookUri)) { continue }
        $publishing=$hookUri.AbsolutePath -in @('/internal/git-branch-events','/internal/git-sync/events') -or
            $hookUri.AbsolutePath -match '^/api/(v1/)?dbt/.*webhook'
        if ($publishing -and $hook.active) {
            $result=Invoke-GiteaApi 'PATCH' $BaseUri "$path/$($hook.id)" $Token @{active=$false}
            if ($result.StatusCode -ne 200) { throw '停用旧发布Webhook失败' }
        }
    }
}
# SSH Key 按固定标题幂等核对；标题相同但公钥不同表示身份漂移，必须人工处理。
function Ensure-GiteaSshKey([string] $BaseUri, [string] $Token, [string] $PublicKey) {
    $response = Invoke-GiteaApi 'GET' $BaseUri '/user/keys?limit=50' $Token $null
    if ($response.StatusCode -ne 200) { throw "读取 Gitea SSH Key 失败，状态码：$($response.StatusCode)" }
    $existing = @($response.Data) | Where-Object { $_.title -eq $script:GiteaSshKeyTitle }
    if ($existing.Count -gt 1) { throw 'Gitea 存在多个同名 SSH Key' }
    if ($existing.Count -eq 1) {
        if ($existing[0].key.Trim() -ne $PublicKey.Trim()) { throw 'Gitea 同名 SSH Key 与本地公钥不一致' }
        return
    }

    $created = Invoke-GiteaApi 'POST' $BaseUri '/user/keys' $Token @{
        title = $script:GiteaSshKeyTitle
        key = $PublicKey.Trim()
        read_only = $false
    }
    if ($created.StatusCode -ne 201) { throw "创建 Gitea SSH Key 失败，状态码：$($created.StatusCode)" }
}

# main 保护规则允许正常推送，但应用于管理员并拒绝强推；删除受同一保护规则约束。
function Ensure-MainProtection([string] $BaseUri, [string] $Token) {
    $path = "/repos/$script:GiteaAdminUsername/$script:GiteaRepositoryName/branch_protections/$script:GiteaDefaultBranch"
    $response = Invoke-GiteaApi 'GET' $BaseUri $path $Token $null
    if ($response.StatusCode -eq 404) {
        $created = Invoke-GiteaApi 'POST' $BaseUri "/repos/$script:GiteaAdminUsername/$script:GiteaRepositoryName/branch_protections" $Token @{
            branch_name = $script:GiteaDefaultBranch
            rule_name = $script:GiteaDefaultBranch
            enable_push = $true
            enable_force_push = $false
            block_admin_merge_override = $true
        }
        if ($created.StatusCode -ne 201) { throw "创建 main 保护规则失败，状态码：$($created.StatusCode)" }
        $response = $created
    } elseif ($response.StatusCode -ne 200) {
        throw "读取 main 保护规则失败，状态码：$($response.StatusCode)"
    }

    if ($response.Data.rule_name -ne $script:GiteaDefaultBranch -or !$response.Data.enable_push -or $response.Data.enable_force_push -or !$response.Data.block_admin_merge_override) {
        throw 'Gitea main 保护规则与预期不一致'
    }
}

# Gitea 禁止 Token 删除自身，因此用仅驻留当前进程的管理员密码执行 Basic Auth 撤销。
function Remove-GiteaAccessToken([string] $BaseUri, [string] $Token) {
    if (!$script:GiteaAdminPassword -or !$script:GiteaActiveTokenName) {
        throw '缺少撤销 Gitea 临时 Token 所需的当前进程凭据'
    }
    $credential = [PSCredential]::new($script:GiteaAdminUsername, $script:GiteaAdminPassword)
    $uri = "$BaseUri$script:GiteaApiPrefix/users/$script:GiteaAdminUsername/tokens/$script:GiteaActiveTokenName"
    try {
        $response = Invoke-WebRequest -Uri $uri -Method DELETE -Authentication Basic -Credential $credential `
            -AllowUnencryptedAuthentication -SkipHttpErrorCheck -ErrorAction Stop
    } catch {
        throw "撤销 Gitea 临时 Token 请求失败：$($_.Exception.Message)"
    } finally {
        $credential = $null
        $Token = $null
    }
    if ($response.StatusCode -ne 204) { throw "撤销 Gitea 临时 Token 失败，状态码：$($response.StatusCode)" }
    $script:GiteaActiveTokenName = $null
    $script:GiteaAdminPassword = $null
}

# 内置 SSH Server 当前只使用持久卷中的 RSA 主机公钥；路径或数量异常时拒绝静默换钥。
function Get-GiteaHostPublicKey([string] $Container) {
    $key = (Invoke-Checked docker @('exec', $Container, 'sh', '-c', "test -f '$script:GiteaHostKeyPath' && cat '$script:GiteaHostKeyPath'")) -join "`n"
    $key = $key.Trim()
    if ($key -notmatch '^ssh-rsa\s+[A-Za-z0-9+/=]+(?:\s+.*)?$') {
        throw 'Gitea SSH 主机公钥不存在或格式无效'
    }
    return $key
}

# 专用 known_hosts 首次写入后只接受完全一致的主机、端口和公钥，防止静默信任漂移。
function Ensure-GiteaKnownHost([string] $Path, [int] $Port, [string] $HostPublicKey) {
    $trustedLine = "[127.0.0.1]:$Port $($HostPublicKey.Trim())`n"
    if ((Test-Path -LiteralPath $Path) -and [IO.File]::ReadAllText($Path) -ne $trustedLine) {
        throw 'SSH 主机公钥或端口变化，请核对持久卷；不会自动覆盖已有信任记录'
    }
    [IO.File]::WriteAllText($Path, $trustedLine)
}
