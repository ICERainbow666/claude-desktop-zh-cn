[CmdletBinding()]
param(
    [switch]$Install,
    [switch]$Uninstall,
    [switch]$TranslationOnly,
    [switch]$NoRestart,
    [switch]$PauseAtEnd
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# ============================================================================
# 嵌入的翻译数据（base64 + gzip）
# 由 build-exe.ps1 在构建时注入翻译数据（替换下方变量赋值中的占位符）
# ============================================================================
$TranslationsBlob = "@@TRANSLATIONS_BLOB@@"

# ============================================================================
# 路径初始化
# ============================================================================
$script:packDir = Join-Path ([System.IO.Path]::GetTempPath()) "claude-zh-cn-exe-pack"
$backupDir = Join-Path ([System.IO.Path]::GetTempPath()) "claude-zh-cn-backup"
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)

# ============================================================================
# 解压嵌入的翻译数据到临时目录
# ============================================================================
function Expand-Translations {
    if ($TranslationsBlob.Length -lt 100) {
        Write-Host "[错误] 翻译数据未嵌入（这是模板文件，请用 build-exe.ps1 构建）" -ForegroundColor Red
        exit 1
    }

    if (Test-Path -LiteralPath $script:packDir) {
        Remove-Item -LiteralPath $script:packDir -Recurse -Force -ErrorAction SilentlyContinue
    }
    [System.IO.Directory]::CreateDirectory($script:packDir) | Out-Null

    try {
        Add-Type -AssemblyName System.IO.Compression
        Add-Type -AssemblyName System.IO.Compression.FileSystem

        $bytes = [System.Convert]::FromBase64String($TranslationsBlob)
        $ms = New-Object System.IO.MemoryStream(,$bytes)
        $zip = New-Object System.IO.Compression.ZipArchive($ms, [System.IO.Compression.ZipArchiveMode]::Read)

        $fileCount = 0
        foreach ($entry in $zip.Entries) {
            $targetPath = Join-Path $script:packDir $entry.FullName
            $parent = Split-Path -Parent $targetPath
            if ($parent) { [System.IO.Directory]::CreateDirectory($parent) | Out-Null }
            $reader = New-Object System.IO.StreamReader($entry.Open(), [System.Text.Encoding]::UTF8)
            $content = $reader.ReadToEnd()
            $reader.Close()
            [System.IO.File]::WriteAllText($targetPath, $content, $utf8NoBom)
            $fileCount++
        }
        $zip.Dispose()
        $ms.Close()
        Write-Host "已释放 $fileCount 个翻译文件" -ForegroundColor DarkGray
    }
    catch {
        Write-Host "[错误] 解压翻译数据失败: $($_.Exception.Message)" -ForegroundColor Red
        exit 1
    }
}

function Cleanup-TempPack {
    if ($script:packDir -and (Test-Path -LiteralPath $script:packDir)) {
        Remove-Item -LiteralPath $script:packDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ============================================================================
# 管理员权限
# ============================================================================
function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Ensure-Administrator {
    param(
        [string[]]$Arguments = @()
    )

    if (Test-IsAdministrator) {
        return
    }

    $exePath = [Environment]::GetCommandLineArgs()[0]
    if (-not $exePath -or -not (Test-Path -LiteralPath $exePath)) {
        $exePath = $MyInvocation.MyCommand.Path
    }
    if (-not $exePath) {
        Write-Host "[错误] 无法确定可执行文件路径，请以管理员身份运行" -ForegroundColor Red
        exit 1
    }

    $argumentList = @()
    foreach ($a in $Arguments) { $argumentList += $a }

    try {
        Start-Process -FilePath $exePath -Verb RunAs -Wait -ArgumentList $argumentList | Out-Null
    }
    catch {
        Write-Host "[错误] 需要管理员权限才能运行" -ForegroundColor Red
    }
    exit
}

function Wait-BeforeExit {
    if (-not $PauseAtEnd) {
        return
    }
    Write-Host ""
    [void](Read-Host "按回车关闭窗口")
}

function Write-Utf8File {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent) {
        [System.IO.Directory]::CreateDirectory($parent) | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Content, $utf8NoBom)
}

# ============================================================================
# 查找 Claude Desktop
# ============================================================================
function Find-ClaudePath {
    try {
        $pkg = Get-AppxPackage -Name Claude -ErrorAction Stop |
            Sort-Object Version -Descending |
            Select-Object -First 1
        if ($pkg -and $pkg.InstallLocation -and (Test-Path -LiteralPath $pkg.InstallLocation)) {
            return [pscustomobject]@{
                Path = [string]$pkg.InstallLocation
                Version = [string]$pkg.Version.ToString()
            }
        }
    }
    catch {
    }

    try {
        $deployments = Get-ChildItem "HKLM:\Software\Microsoft\Windows\CurrentVersion\Appx\AppxAllUserStore\Deployments" -ErrorAction Stop |
            Where-Object { $_.PSChildName -like "Claude*" } |
            Sort-Object PSChildName -Descending

        foreach ($deployment in $deployments) {
            $candidate = Join-Path ${env:ProgramFiles} "WindowsApps\$($deployment.PSChildName)"
            if (Test-Path -LiteralPath $candidate) {
                # Extract version from folder name: Claude_1.28929.0.0_x64__pzs8sxrjxfjjc
                $ver = ""
                if ($deployment.PSChildName -match "Claude_(\d+\.\d+\.\d+\.\d+)") { $ver = $Matches[1] }
                return [pscustomobject]@{ Path = [string]$candidate; Version = [string]$ver }
            }
        }
    }
    catch {
    }

    $windowsApps = Join-Path ${env:ProgramFiles} "WindowsApps"
    if (Test-Path -LiteralPath $windowsApps) {
        $candidate = Get-ChildItem -LiteralPath $windowsApps -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like "Claude*" } |
            Sort-Object Name -Descending |
            Select-Object -First 1

        if ($candidate) {
            $ver = ""
            if ($candidate.Name -match "Claude_(\d+\.\d+\.\d+\.\d+)") { $ver = $Matches[1] }
            return [pscustomobject]@{ Path = [string]$candidate.FullName; Version = [string]$ver }
        }
    }

    return $null
}

function Get-ResourcesPath {
    param(
        [Parameter(Mandatory = $true)][string]$ClaudePath
    )
    $resourcesPath = Join-Path $ClaudePath "app\resources"
    if (Test-Path -LiteralPath $resourcesPath) {
        return $resourcesPath
    }
    return $null
}

function Grant-WriteAccess {
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }
    try {
        $item = Get-Item -LiteralPath $Path -ErrorAction Stop
        $takeownArgs = @("/f", $Path, "/a")
        if ($item.PSIsContainer) {
            $takeownArgs += @("/r", "/d", "Y")
        }
        & takeown.exe @takeownArgs | Out-Null
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        if ($identity) {
            & icacls.exe $Path "/grant" "${identity}:(F)" "/t" "/c" | Out-Null
        }
    }
    catch {
    }
}

function Backup-File {
    param(
        [Parameter(Mandatory = $true)][string]$Path
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        return
    }
    [System.IO.Directory]::CreateDirectory($backupDir) | Out-Null
    Copy-Item -LiteralPath $Path -Destination (Join-Path $backupDir (Split-Path $Path -Leaf)) -Force
}

# ============================================================================
# JS 语言注册补丁
# ============================================================================
function Patch-JsLanguage {
    param(
        [Parameter(Mandatory = $true)][string]$ResourcesPath
    )

    $assetsDir = Join-Path $ResourcesPath "ion-dist\assets\v1"
    if (-not (Test-Path -LiteralPath $assetsDir -PathType Container)) {
        Write-Host "  [警告] 未找到 assets 目录，跳过 JS 补丁" -ForegroundColor Yellow
        return $false
    }

    $jsFiles = Get-ChildItem -LiteralPath $assetsDir -Filter "*.js" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -lt 10MB }
    if (-not $jsFiles) {
        Write-Host "  [警告] 未找到 JS 文件，跳过 JS 补丁" -ForegroundColor Yellow
        return $false
    }

    $exactOldArr = '["en-US","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID"]'
    $exactNewArr = '["en-US","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID","zh-CN"]'
    $exactOldObj = ',"id-ID":"id"}'
    $exactNewObj = ',"id-ID":"id","zh-CN":"zh"}'
    $regexObj = [regex]'((?:\w+)=\{"en-US":"[^"]+"(?:,"[^"]+":")[^"]*"),?\}'
    $regexArr = [regex]'((?:\w+)=\["en-US"(?:,"[^"]+")*),?\]'

    $patched = $false

    foreach ($jsFile in $jsFiles) {
        Grant-WriteAccess -Path $jsFile.FullName
        $content = [System.IO.File]::ReadAllText($jsFile.FullName)
        if (-not $content.Contains('"en-US"')) { continue }
        if ($content -match '\w+=\["en-US"(?:,"[^"]+")*,"zh-CN"(?:,"[^"]+")*]' -and
            $content -match '\w+=\{"en-US":"[^"]+"[^}]*"zh-CN":"[^"]+"[^}]*}') {
            Write-Host "  已注册: $($jsFile.Name)"
            $patched = $true
            continue
        }

        Backup-File -Path $jsFile.FullName
        $filePatched = $false

        if ($content.Contains($exactOldArr)) {
            $content = $content.Replace($exactOldArr, $exactNewArr)
            Write-Host "  JS补丁已应用(数组): $($jsFile.Name)"
            $filePatched = $true
        }
        if ($content.Contains($exactOldObj)) {
            $content = $content.Replace($exactOldObj, $exactNewObj)
            Write-Host "  JS补丁已应用(对象): $($jsFile.Name)"
            $filePatched = $true
        }
        if ($filePatched) {
            Write-Utf8File -Path $jsFile.FullName -Content $content
            $patched = $true
            continue
        }

        $newContent = $regexObj.Replace($content, '$1,"zh-CN":"zh"}', 1)
        if ($newContent -ne $content) {
            Write-Utf8File -Path $jsFile.FullName -Content $newContent
            Write-Host "  JS补丁已应用(对象正则): $($jsFile.Name)"
            $patched = $true
            continue
        }
        $newContent = $regexArr.Replace($content, '$1,"zh-CN"]', 1)
        if ($newContent -ne $content) {
            Write-Utf8File -Path $jsFile.FullName -Content $newContent
            Write-Host "  JS补丁已应用(数组正则): $($jsFile.Name)"
            $patched = $true
            continue
        }

        if ($content.Contains('"de-DE"') -and $content.Contains('"id-ID"')) {
            Write-Host "  [提示] 未匹配到语言列表: $($jsFile.Name)（正常，该文件格式不同，不影响安装）" -ForegroundColor DarkGray
        }
    }

    if (-not $patched) {
        Write-Host "  [警告] 未在任何 JS 文件中找到语言列表 (Claude 可能已更新)" -ForegroundColor Yellow
    }
    return $patched
}

function Unpatch-JsLanguage {
    param(
        [Parameter(Mandatory = $true)][string]$ResourcesPath
    )

    $assetsDir = Join-Path $ResourcesPath "ion-dist\assets\v1"
    if (-not (Test-Path -LiteralPath $assetsDir -PathType Container)) {
        Write-Host "  [警告] 未找到 assets 目录" -ForegroundColor Yellow
        return
    }

    $jsFiles = Get-ChildItem -LiteralPath $assetsDir -Filter "*.js" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -lt 10MB }
    $exactOldArr = '["en-US","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID","zh-CN"]'
    $exactNewArr = '["en-US","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID"]'
    $exactOldObj = ',"id-ID":"id","zh-CN":"zh"}'
    $exactNewObj = ',"id-ID":"id"}'
    $regexObj = [regex]'((?:\w+)=\{(?:"[^"]+":"[^"]+",)+)"zh-CN":"[^"]+",?\}'
    $regexArr = [regex]'((?:\w+)=\[(?:"[^"]+",)+)"zh-CN",?\]'

    foreach ($jsFile in $jsFiles) {
        $backupPath = Join-Path $backupDir $jsFile.Name

        if (Test-Path -LiteralPath $backupPath -PathType Leaf) {
            Grant-WriteAccess -Path $jsFile.FullName
            Copy-Item -LiteralPath $backupPath -Destination $jsFile.FullName -Force
            Write-Host "  从备份恢复: $($jsFile.Name)"
            continue
        }

        Grant-WriteAccess -Path $jsFile.FullName
        $content = [System.IO.File]::ReadAllText($jsFile.FullName)
        if (-not $content.Contains('"zh-CN"')) { continue }

        $filePatched = $false
        if ($content.Contains($exactOldArr)) {
            $content = $content.Replace($exactOldArr, $exactNewArr)
            Write-Host "  语言注册已恢复(数组): $($jsFile.Name)"
            $filePatched = $true
        }
        if ($content.Contains($exactOldObj)) {
            $content = $content.Replace($exactOldObj, $exactNewObj)
            Write-Host "  语言注册已恢复(对象): $($jsFile.Name)"
            $filePatched = $true
        }
        if ($filePatched) {
            Write-Utf8File -Path $jsFile.FullName -Content $content
            continue
        }

        $newContent = $regexObj.Replace($content, '$1}', 1)
        if ($newContent -ne $content) {
            Write-Utf8File -Path $jsFile.FullName -Content $newContent
            Write-Host "  语言注册已恢复(对象正则): $($jsFile.Name)"
            continue
        }
        $newContent = $regexArr.Replace($content, '$1]', 1)
        if ($newContent -ne $content) {
            Write-Utf8File -Path $jsFile.FullName -Content $newContent
            Write-Host "  语言注册已恢复(数组正则): $($jsFile.Name)"
            continue
        }

        Write-Host "  [警告] 无法移除 zh-CN: $($jsFile.Name)" -ForegroundColor Yellow
        Write-Host "  建议重新安装 Claude Desktop" -ForegroundColor Yellow
    }

    if (Test-Path -LiteralPath $backupDir -PathType Container) {
        Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "  备份已清理"
    }
}

# ============================================================================
# 硬编码字符串补丁（仅旧版本）
# ============================================================================
function Patch-HardcodedStrings {
    param(
        [Parameter(Mandatory = $true)][string]$ResourcesPath
    )
    $assetsDir = Join-Path $ResourcesPath "ion-dist\assets\v1"
    if (-not (Test-Path -LiteralPath $assetsDir -PathType Container)) { return }

    $replacements = @(
        @{ Old = '?"New task":"New chat"'; New = '?"新任务":"新对话"' },
        @{ Old = '||"New task"'; New = '||"新任务"' },
        @{ Old = 'baseDescription:"New chat"'; New = 'baseDescription:"新对话"' },
        @{ Old = 'baseDescription:"New task"'; New = 'baseDescription:"新任务"' },
        @{ Old = 'recents:"Recents",shared:"Shared"'; New = 'recents:"最近",shared:"共享"' },
        @{ Old = 'all:"All",active:"Active",archived:"Archived"'; New = 'all:"全部",active:"活跃",archived:"已归档"' },
        @{ Old = 'all:"No tasks yet."'; New = 'all:"暂无任务。"' },
        @{ Old = 'active:"No active tasks."'; New = 'active:"没有活跃任务。"' },
        @{ Old = 'archived:"No archived tasks."'; New = 'archived:"没有已归档任务。"' },
        @{ Old = 'newTask:{defaultMessage:"New task"'; New = 'newTask:{defaultMessage:"新任务"' },
        @{ Old = 'newRoutine:{defaultMessage:"New code session"'; New = 'newRoutine:{defaultMessage:"新建代码会话"' },
        @{ Old = 'code:"New session"'; New = 'code:"新建会话"' },
        @{ Old = 'code:"New code session"'; New = 'code:"新建代码会话"' },
        @{ Old = 'cowork:"New task"'; New = 'cowork:"新任务"' },
        @{ Old = 'chat:"New chat"'; New = 'chat:"新对话"' },
        @{ Old = 'label:"New session"'; New = 'label:"新建会话"' },
        @{ Old = 'label:"New chat"'; New = 'label:"新对话"' },
        @{ Old = 'label:"New task"'; New = 'label:"新任务"' },
        @{ Old = 'label:"New code session"'; New = 'label:"新建代码会话"' },
        @{ Old = 'label:"Go to home"'; New = 'label:"返回首页"' },
        @{ Old = 'label:"Phone call"'; New = 'label:"电话"' },
        @{ Old = 'title:"New session"'; New = 'title:"新建会话"' },
        @{ Old = 'title:"New chat"'; New = 'title:"新对话"' },
        @{ Old = 'title:"New task"'; New = 'title:"新任务"' },
        @{ Old = 'title:"Go to home"'; New = 'title:"返回首页"' },
        @{ Old = 'children:"Recents"'; New = 'children:"最近"' },
        @{ Old = '"New code session"'; New = '"新建代码会话"' },
        @{ Old = '"New scheduled task"'; New = '"新建计划任务"' },
        @{ Old = '"New session"'; New = '"新建会话"' },
        @{ Old = '"New chat"'; New = '"新对话"' },
        @{ Old = '"New task"'; New = '"新任务"' },
        @{ Old = '"Go to home"'; New = '"返回首页"' },
        @{ Old = '"Phone call"'; New = '"电话"' },
        @{ Old = '"Recents"'; New = '"最近"' },
        @{ Old = '"Shared"'; New = '"共享"' },
        @{ Old = '"No tasks yet."'; New = '"暂无任务。"' },
        @{ Old = '"No active tasks."'; New = '"没有活跃任务。"' },
        @{ Old = '"No archived tasks."'; New = '"没有已归档任务。"' }
    )

    $patched = 0
    $jsFiles = Get-ChildItem -LiteralPath $assetsDir -Filter "*.js" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -lt 10MB }

    foreach ($jsFile in $jsFiles) {
        $content = [System.IO.File]::ReadAllText($jsFile.FullName)
        $changed = $false
        foreach ($r in $replacements) {
            if ($content.Contains($r.Old)) {
                $content = $content.Replace($r.Old, $r.New)
                $changed = $true
                $patched++
            }
        }
        if ($changed) {
            Grant-WriteAccess -Path $jsFile.FullName
            Write-Utf8File -Path $jsFile.FullName -Content $content
            Write-Host "  硬编码替换: $($jsFile.Name)"
        }
    }
    if ($patched -gt 0) {
        Write-Host "  共替换 $patched 处硬编码字符串"
    }
}

function Unpatch-HardcodedStrings {
    param(
        [Parameter(Mandatory = $true)][string]$ResourcesPath
    )
    $assetsDir = Join-Path $ResourcesPath "ion-dist\assets\v1"
    if (-not (Test-Path -LiteralPath $assetsDir -PathType Container)) { return }

    $reversals = @(
        @{ Old = '?"新任务":"新对话"'; New = '?"New task":"New chat"' },
        @{ Old = '||"新任务"'; New = '||"New task"' },
        @{ Old = 'baseDescription:"新对话"'; New = 'baseDescription:"New chat"' },
        @{ Old = 'baseDescription:"新任务"'; New = 'baseDescription:"New task"' },
        @{ Old = 'recents:"最近",shared:"共享"'; New = 'recents:"Recents",shared:"Shared"' },
        @{ Old = 'all:"全部",active:"活跃",archived:"已归档"'; New = 'all:"All",active:"Active",archived:"Archived"' },
        @{ Old = 'all:"暂无任务。"'; New = 'all:"No tasks yet."' },
        @{ Old = 'active:"没有活跃任务。"'; New = 'active:"No active tasks."' },
        @{ Old = 'archived:"没有已归档任务。"'; New = 'archived:"No archived tasks."' },
        @{ Old = 'recents:"暂无任务。"'; New = 'recents:"No tasks yet."' },
        @{ Old = 'shared:"您还没有共享任何任务。"'; New = 'shared:"You haven''t shared any tasks yet."' },
        @{ Old = 'noResults:"没有匹配的任务。"'; New = 'noResults:"No tasks match your search."' },
        @{ Old = 'searchPlaceholder:"筛选任务"'; New = 'searchPlaceholder:"Filter tasks"' },
        @{ Old = 'defaultMessage:"新建会话"'; New = 'defaultMessage:"New session"' },
        @{ Old = 'defaultMessage:"新对话"'; New = 'defaultMessage:"New chat"' },
        @{ Old = 'defaultMessage:"新任务"'; New = 'defaultMessage:"New task"' },
        @{ Old = 'defaultMessage:"新建代码会话"'; New = 'defaultMessage:"New code session"' },
        @{ Old = 'defaultMessage:"返回首页"'; New = 'defaultMessage:"Go to home"' },
        @{ Old = 'defaultMessage:"电话"'; New = 'defaultMessage:"Phone call"' },
        @{ Old = 'defaultMessage:"最近"'; New = 'defaultMessage:"Recents"' },
        @{ Old = 'defaultMessage:"共享"'; New = 'defaultMessage:"Shared"' },
        @{ Old = 'defaultMessage:"暂无任务。"'; New = 'defaultMessage:"No tasks yet."' },
        @{ Old = 'defaultMessage:"没有活跃任务。"'; New = 'defaultMessage:"No active tasks."' },
        @{ Old = 'defaultMessage:"没有已归档任务。"'; New = 'defaultMessage:"No archived tasks."' },
        @{ Old = 'label:"新建会话"'; New = 'label:"New session"' },
        @{ Old = 'label:"新对话"'; New = 'label:"New chat"' },
        @{ Old = 'label:"新任务"'; New = 'label:"New task"' },
        @{ Old = 'label:"新建代码会话"'; New = 'label:"New code session"' },
        @{ Old = 'label:"返回首页"'; New = 'label:"Go to home"' },
        @{ Old = 'label:"电话"'; New = 'label:"Phone call"' },
        @{ Old = 'title:"新建会话"'; New = 'title:"New session"' },
        @{ Old = 'title:"新对话"'; New = 'title:"New chat"' },
        @{ Old = 'title:"新任务"'; New = 'title:"New task"' },
        @{ Old = 'title:"返回首页"'; New = 'title:"Go to home"' },
        @{ Old = 'children:"最近"'; New = 'children:"Recents"' },
        @{ Old = 'placeholder:"新建会话"'; New = 'placeholder:"New session"' },
        @{ Old = 'placeholder:"新对话"'; New = 'placeholder:"New chat"' },
        @{ Old = 'placeholder:"新任务"'; New = 'placeholder:"New task"' },
        @{ Old = 'code:"新建会话"'; New = 'code:"New session"' },
        @{ Old = 'code:"新建代码会话"'; New = 'code:"New code session"' },
        @{ Old = 'cowork:"新任务"'; New = 'cowork:"New task"' },
        @{ Old = 'chat:"新对话"'; New = 'chat:"New chat"' },
        @{ Old = 'newTask:{defaultMessage:"新任务"'; New = 'newTask:{defaultMessage:"New task"' },
        @{ Old = 'newRoutine:{defaultMessage:"新建代码会话"'; New = 'newRoutine:{defaultMessage:"New code session"' },
        @{ Old = '"新建会话"'; New = '"New session"' },
        @{ Old = '"新对话"'; New = '"New chat"' },
        @{ Old = '"新任务"'; New = '"New task"' },
        @{ Old = '"新建代码会话"'; New = '"New code session"' },
        @{ Old = '"新建计划任务"'; New = '"New scheduled task"' },
        @{ Old = '"返回首页"'; New = '"Go to home"' },
        @{ Old = '"电话"'; New = '"Phone call"' },
        @{ Old = '"最近"'; New = '"Recents"' },
        @{ Old = '"共享"'; New = '"Shared"' },
        @{ Old = '"暂无任务。"'; New = '"No tasks yet."' },
        @{ Old = '"没有活跃任务。"'; New = '"No active tasks."' },
        @{ Old = '"没有已归档任务。"'; New = '"No archived tasks."' },
        @{ Old = '"重试。"'; New = '"Try again."' }
    )

    $restored = 0
    $jsFiles = Get-ChildItem -LiteralPath $assetsDir -Filter "*.js" -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Length -lt 10MB }

    foreach ($jsFile in $jsFiles) {
        $content = [System.IO.File]::ReadAllText($jsFile.FullName)
        $changed = $false
        foreach ($r in $reversals) {
            if ($content.Contains($r.Old)) {
                $content = $content.Replace($r.Old, $r.New)
                $changed = $true
                $restored++
            }
        }
        if ($changed) {
            Grant-WriteAccess -Path $jsFile.FullName
            Write-Utf8File -Path $jsFile.FullName -Content $content
            Write-Host "  还原硬编码字符串: $($jsFile.Name)"
        }
    }
    if ($restored -gt 0) {
        Write-Host "  共还原 $restored 处硬编码字符串"
    } else {
        Write-Host "  未发现需要还原的硬编码字符串"
    }
}

# ============================================================================
# 配置 / 缓存
# ============================================================================
function Test-IsNewUserDataLayout {
    param([Parameter(Mandatory = $true)][string]$Version)
    return ([version]$Version -ge [version]"1.15000.0.0")
}

function Test-UseHardcodedStrings {
    param([Parameter(Mandatory = $true)][string]$TranslationVersion)
    return @("1.12603.1.0", "1.13576.0.0") -contains $TranslationVersion
}

function Get-ClaudeConfigPaths {
    param([Parameter(Mandatory = $true)][string]$Version)
    $packageBase = Join-Path ${env:LOCALAPPDATA} "Packages\Claude_pzs8sxrjxfjjc"
    if (Test-IsNewUserDataLayout -Version $Version) {
        return @(
            (Join-Path ${env:LOCALAPPDATA} "Claude-3p\config.json"),
            (Join-Path ${env:LOCALAPPDATA} "Claude\config.json")
        ) | Select-Object -Unique
    }
    return @(
        (Join-Path $packageBase "LocalCache\Roaming\Claude\config.json"),
        (Join-Path $packageBase "LocalCache\Roaming\Claude-3p\config.json"),
        (Join-Path ${env:APPDATA} "Claude\config.json")
    ) | Select-Object -Unique
}

function Update-Config {
    param(
        [Parameter(Mandatory = $true)][string]$Locale,
        [Parameter(Mandatory = $true)][string]$Version
    )
    $configPaths = Get-ClaudeConfigPaths -Version $Version
    foreach ($configPath in $configPaths) {
        if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) { continue }
        try {
            $raw = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8
            $config = $raw | ConvertFrom-Json
            if ($config.PSObject.Properties.Name -contains "locale") {
                $config.locale = $Locale
            } else {
                $config | Add-Member -NotePropertyName "locale" -NotePropertyValue $Locale
            }
            $json = $config | ConvertTo-Json -Depth 100
            Write-Utf8File -Path $configPath -Content $json
            Write-Host "  $(Split-Path $configPath -Leaf)"
        }
        catch {
            Write-Host "  [警告] 配置更新失败: $(Split-Path $configPath -Leaf) ($($_.Exception.Message))" -ForegroundColor Yellow
        }
    }
}

function Clear-ClaudeRuntimeCache {
    param([Parameter(Mandatory = $true)][string]$Version)
    $cacheNames = @("Cache", "Code Cache", "GPUCache", "DawnGraphiteCache", "DawnWebGPUCache", "Session Storage", "fcache")
    $packageBase = Join-Path ${env:LOCALAPPDATA} "Packages\Claude_pzs8sxrjxfjjc"
    if (Test-IsNewUserDataLayout -Version $Version) {
        $cacheBases = @(
            (Join-Path ${env:LOCALAPPDATA} "Claude-3p"),
            (Join-Path ${env:LOCALAPPDATA} "Claude")
        ) | Select-Object -Unique
    } else {
        $cacheBases = @(
            (Join-Path $packageBase "LocalCache\Roaming\Claude"),
            (Join-Path $packageBase "LocalCache\Roaming\Claude-3p")
        ) | Select-Object -Unique
    }
    foreach ($base in $cacheBases) {
        if (-not (Test-Path -LiteralPath $base -PathType Container)) { continue }
        try {
            $baseResolved = (Resolve-Path -LiteralPath $base).Path
            foreach ($name in $cacheNames) {
                $target = Join-Path $baseResolved $name
                if (-not (Test-Path -LiteralPath $target)) { continue }
                $resolved = (Resolve-Path -LiteralPath $target).Path
                if ($resolved -like "$baseResolved*") {
                    Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
                    Write-Host "  已清理缓存: $name"
                }
            }
        }
        catch {
            Write-Host "  [警告] 清理缓存失败: $base ($($_.Exception.Message))" -ForegroundColor Yellow
        }
    }
}

# ============================================================================
# Claude 启动
# ============================================================================
function Get-ClaudeApplicationId {
    param([Parameter(Mandatory = $true)][string]$ClaudePath)
    $manifestPath = Join-Path $ClaudePath "AppxManifest.xml"
    if (-not (Test-Path -LiteralPath $manifestPath -PathType Leaf)) { return $null }
    try {
        [xml]$manifest = Get-Content -LiteralPath $manifestPath -Raw
        $application = @($manifest.Package.Applications.Application | Select-Object -First 1)[0]
        if ($application -and $application.Id) { return [string]$application.Id }
    } catch {}
    return $null
}

function Get-ClaudePackageFamilyName {
    param([Parameter(Mandatory = $true)][string]$ClaudePath)
    try {
        $resolvedClaudePath = [System.IO.Path]::GetFullPath($ClaudePath).TrimEnd("\")
        $pkg = Get-AppxPackage -Name Claude -ErrorAction Stop |
            Sort-Object Version -Descending |
            Where-Object {
                $_.InstallLocation -and
                ([System.IO.Path]::GetFullPath($_.InstallLocation).TrimEnd("\") -ieq $resolvedClaudePath)
            } |
            Select-Object -First 1
        if ($pkg -and $pkg.PackageFamilyName) { return [string]$pkg.PackageFamilyName }
    } catch {}
    try {
        [xml]$manifest = Get-Content -LiteralPath (Join-Path $ClaudePath "AppxManifest.xml") -Raw
        $identityName = [string]$manifest.Package.Identity.Name
        $folderName = Split-Path -Leaf $ClaudePath
        if ($identityName -and ($folderName -match "__([^_\\]+)$")) {
            return "$identityName`_$($Matches[1])"
        }
    } catch {}
    return $null
}

function Get-ClaudeAppUserModelId {
    param([Parameter(Mandatory = $true)][string]$ClaudePath)
    $packageFamilyName = Get-ClaudePackageFamilyName -ClaudePath $ClaudePath
    $applicationId = Get-ClaudeApplicationId -ClaudePath $ClaudePath
    if ($packageFamilyName -and $applicationId) { return "$packageFamilyName!$applicationId" }
    return $null
}

function Start-ClaudeWithExplorer {
    param([Parameter(Mandatory = $true)][string]$Target)
    try {
        $argument = $Target
        if ($Target -notlike "shell:*") { $argument = "`"$Target`"" }
        Start-Process -FilePath "explorer.exe" -ArgumentList $argument | Out-Null
        return $true
    } catch { return $false }
}

function Start-ClaudeWithWmi {
    param([Parameter(Mandatory = $true)][string]$ExePath)
    try {
        $workingDirectory = Split-Path -Parent $ExePath
        $result = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{
            CommandLine      = "`"$ExePath`""
            CurrentDirectory = $workingDirectory
        }
        return ($result.ReturnValue -eq 0)
    } catch { return $false }
}

function Start-ClaudeDetached {
    param([Parameter(Mandatory = $true)][string]$ClaudePath)
    $appUserModelId = Get-ClaudeAppUserModelId -ClaudePath $ClaudePath
    if ($appUserModelId) {
        if (Start-ClaudeWithExplorer -Target "shell:AppsFolder\$appUserModelId") { return $true }
    }
    $exe = Join-Path $ClaudePath "app\claude.exe"
    if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) { return $false }
    if (Start-ClaudeWithExplorer -Target $exe) { return $true }
    return (Start-ClaudeWithWmi -ExePath $exe)
}

function Stop-ClaudeProcess {
    Write-Host "  正在关闭 Claude Desktop..."
    try { Stop-Process -Name "claude" -Force -ErrorAction SilentlyContinue } catch {}
    Start-Sleep -Seconds 3
    Write-Host "  Claude Desktop 已关闭"
}

function Restart-Claude {
    $claudeFound = Find-ClaudePath
    if (-not $claudeFound) { return }
    if (Start-ClaudeDetached -ClaudePath $claudeFound.Path) {
        Start-Sleep -Seconds 3
        Write-Host "Claude Desktop 已重启"
    } else {
        Write-Host "  [警告] 自动启动 Claude 失败，请手动打开 Claude Desktop" -ForegroundColor Yellow
    }
}

# ============================================================================
# 翻译文件匹配
# ============================================================================
function Get-RequiredTranslationFiles {
    param([Parameter(Mandatory = $true)][string]$InstalledVersion)

    $installed = [version]$InstalledVersion

    $available = Get-ChildItem -LiteralPath $script:packDir -Directory |
        Where-Object { $_.Name -match '^\d+\.\d+\.\d+\.\d+$' } |
        ForEach-Object { [pscustomobject]@{ Name = $_.Name; Path = $_.FullName; Ver = [version]$_.Name } } |
        Sort-Object Ver -Descending

    if (-not $available) {
        throw "翻译数据释放失败：临时目录中没有找到任何版本"
    }

    $matched = $available | Where-Object { $_.Ver -eq $installed } | Select-Object -First 1
    if (-not $matched) {
        $matched = $available | Where-Object { $_.Ver -lt $installed } | Select-Object -First 1
    }
    if (-not $matched) {
        $matched = $available | Sort-Object Ver | Select-Object -First 1
    }

    $versionDir = $matched.Path
    $script:ActualTranslationVersion = $matched.Name

    if ($matched.Name -eq $InstalledVersion) {
        Write-Host "  翻译版本: $($matched.Name) (精确匹配)" -ForegroundColor Green
        $script:VersionMismatch = $false
    } else {
        $script:VersionMismatch = $true
        Write-Host ""
        Write-Host "  ┌─────────────────────────────────────────────────────┐" -ForegroundColor Yellow
        Write-Host "  │ [注意] 当前 Claude 版本: $InstalledVersion" -ForegroundColor Yellow
        Write-Host "  │        实际使用翻译:   $($matched.Name)" -ForegroundColor Yellow
        Write-Host "  │ 如有适配问题请反馈: https://github.com/ICERainbow666/claude-desktop-zh-cn/issues" -ForegroundColor Yellow
        Write-Host "  └─────────────────────────────────────────────────────┘" -ForegroundColor Yellow
    }

    $required = @(
        [pscustomobject]@{ Name = "ion-dist"; Path = (Join-Path $versionDir "ion-dist\zh-CN.json") },
        [pscustomobject]@{ Name = "desktop-shell"; Path = (Join-Path $versionDir "desktop-shell\zh-CN.json") },
        [pscustomobject]@{ Name = "dynamic"; Path = (Join-Path $versionDir "ion-dist\dynamic\zh-CN.json") },
        # 5.x 起新增：frame-shell（工件/代码预览面板）翻译，旧版本可能没有，允许缺失
        [pscustomobject]@{ Name = "frame-shell"; Path = (Join-Path $versionDir "frame-shell\zh-CN.json") }
    )

    return $required
}

function Resolve-ClaudeResources {
    $found = Find-ClaudePath
    if (-not $found) { throw "未检测到 Claude Desktop" }
    $resourcesPath = Get-ResourcesPath -ClaudePath $found.Path
    if (-not $resourcesPath) { throw "未找到 resources 目录" }
    return [pscustomobject]@{
        ClaudePath = $found.Path
        Version = $found.Version
        ResourcesPath = $resourcesPath
    }
}

# ============================================================================
# 安装 / 卸载
# ============================================================================
# ============================================================================
# Claude Desktop 4.x（asar 打包）支持
# 4.x 起 i18n JSON 与语言列表 JS 全部打包进 ion-dist.asar / app.asar，
# 且 exe 启用了 Electron asar 完整性校验 fuse。安装流程：
#   1. 备份 claude.exe + ion-dist.asar + app.asar
#   2. 补丁 exe 的 fuse 字节（禁用完整性校验，1 字节）
#   3. 向两个 asar 追加 zh-CN 翻译 + 补丁语言列表 JS（数据段不动，只重写头部）
# 卸载 = 从备份还原。
# ============================================================================
Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;

namespace ClaudeLangPack {
    public static class AsarTool {
        static readonly byte[] FuseSentinel = Encoding.ASCII.GetBytes("dL7pKGdnNz796PbbjQWNKmHXBZaB9tsX");

        public static string PatchFuse(string exePath) {
            byte[] buf = File.ReadAllBytes(exePath);
            int idx = IndexOf(buf, FuseSentinel, 0);
            if (idx < 0) return "notfound";
            int off = idx + 32 + 2 + 4; // sentinel(32) + version(1) + length(1) + fuse index 4 (EnableEmbeddedAsarIntegrityValidation)
            if (off >= buf.Length) return "notfound";
            if (buf[off] == (byte)'0') return "already";
            if (buf[off] != (byte)'1') return "unexpected:" + buf[off];
            buf[off] = (byte)'0';
            File.WriteAllBytes(exePath, buf);
            return "patched";
        }

        public class HeaderInfo {
            public string Json;
            public long PickleSize;
            public long BaseOffset;
            public long FileSize;
        }

        public static HeaderInfo ReadHeader(string asarPath) {
            using (FileStream fs = File.OpenRead(asarPath)) {
                byte[] head = new byte[16];
                ReadExact(fs, head, 16);
                long S = BitConverter.ToUInt32(head, 4);
                long strLen = BitConverter.ToUInt32(head, 12);
                byte[] jsonBuf = new byte[strLen];
                ReadExact(fs, jsonBuf, (int)strLen);
                return new HeaderInfo {
                    Json = Encoding.UTF8.GetString(jsonBuf),
                    PickleSize = S,
                    BaseOffset = 8 + S,
                    FileSize = new FileInfo(asarPath).Length
                };
            }
        }

        // entry format: "<name>":{"size":N,"offset":"O","integrity":{...}}
        // offsets unique per file; find entry whose [O, O+N) contains targetRel,
        // return [openBracePos, closeBraceEnd) of the entry value object
        public static int[] FindEntryByDataOffset(string json, long targetRel) {
            var rx = new Regex("\"size\":(\\d+),\"offset\":\"(\\d+)\"", RegexOptions.Compiled);
            foreach (Match m in rx.Matches(json)) {
                long size = long.Parse(m.Groups[1].Value);
                long off = long.Parse(m.Groups[2].Value);
                if (targetRel >= off && targetRel < off + size) {
                    int brace = json.LastIndexOf("\":{", m.Index, StringComparison.Ordinal);
                    if (brace < 0) return null;
                    int objStart = brace + 2;
                    int depth = 0; bool inStr = false;
                    for (int i = objStart; i < json.Length; i++) {
                        char c = json[i];
                        if (inStr) { if (c == '\\') i++; else if (c == '"') inStr = false; }
                        else {
                            if (c == '"') inStr = true;
                            else if (c == '{') depth++;
                            else if (c == '}') { depth--; if (depth == 0) return new int[] { objStart, i + 1 }; }
                        }
                    }
                    return null;
                }
            }
            return null;
        }

        // 跳过 json 中从 start（应为 '{'）开始的平衡对象，返回其闭合 '}' 之后的位置
        static int SkipJsonObject(string json, int start) {
            int depth = 0; bool inStr = false;
            for (int i = start; i < json.Length; i++) {
                char c = json[i];
                if (inStr) { if (c == '\\') i++; else if (c == '"') inStr = false; }
                else {
                    if (c == '"') inStr = true;
                    else if (c == '{') depth++;
                    else if (c == '}') { depth--; if (depth == 0) return i + 1; }
                }
            }
            return -1;
        }

        // 在 filesObjStart（一个 files 对象的 '{' 位置）的直接子项中查找名为 name 的子对象，
        // 返回该子对象值 '{' 的位置；找不到返回 -1。尊重嵌套与字符串转义。
        static int FindChildObjectStart(string json, int filesObjStart, string name) {
            string needle = "\"" + name + "\"";
            int i = filesObjStart + 1;
            while (i < json.Length) {
                if (json[i] == '}') return -1;
                if (json[i] != '"') { i++; continue; }
                int keyStart = i;
                i++;
                while (i < json.Length) {
                    if (json[i] == '\\') { i += 2; continue; }
                    if (json[i] == '"') break;
                    i++;
                }
                string key = json.Substring(keyStart, i - keyStart + 1);
                i++;
                while (i < json.Length && json[i] != ':') i++;
                i++;
                while (i < json.Length && json[i] == ' ') i++;
                if (i >= json.Length) return -1;
                if (json[i] == '{') {
                    if (key == needle) return i;
                    i = SkipJsonObject(json, i);
                    if (i < 0) return -1;
                } else {
                    while (i < json.Length && json[i] != ',' && json[i] != '}') i++;
                }
                if (i < json.Length && json[i] == ',') i++;
            }
            return -1;
        }

        // 定位 entryPath（"a/b/c.json"）的目标目录：逐级进入子目录的 files 对象，
        // 返回插入点（目标目录 files 对象 '{' 之后）。与朴素子串搜索不同，
        // 本方法尊重嵌套层级，避免把条目插进同名但更深层的目录。
        public static int LocateDirInsertPos(string json, string entryPath) {
            string[] parts = entryPath.Split('/');
            int rootFiles = json.IndexOf("\"files\":{", StringComparison.Ordinal);
            if (rootFiles < 0) throw new Exception("header 中未找到根 files 对象");
            int obj = rootFiles + 8; // '{' 位置（"files":{ 中 '{' 在第 9 个字符）
            for (int i = 0; i < parts.Length - 1; i++) {
                int child = FindChildObjectStart(json, obj, parts[i]);
                if (child < 0) throw new Exception("未找到目录条目: " + parts[i]);
                int files = json.IndexOf("\"files\":{", child, StringComparison.Ordinal);
                if (files < 0) throw new Exception("未找到目录条目: " + parts[i]);
                obj = files + 8;
            }
            return obj + 1; // 插入点：目标目录 files 对象 '{' 之后
        }

        public static int[] FindEntryObject(string json, string name) {
            string key = "\"" + name + "\":{";
            int start = json.IndexOf(key, StringComparison.Ordinal);
            if (start < 0) return null;
            int objStart = start + key.Length - 1;
            int depth = 0; bool inStr = false;
            for (int i = objStart; i < json.Length; i++) {
                char c = json[i];
                if (inStr) { if (c == '\\') i++; else if (c == '"') inStr = false; }
                else {
                    if (c == '"') inStr = true;
                    else if (c == '{') depth++;
                    else if (c == '}') { depth--; if (depth == 0) return new int[] { start, i + 1 }; }
                }
            }
            return null;
        }

        public static byte[] ExtractEntry(string asarPath, long baseOffset, long offset, long size) {
            using (FileStream fs = File.OpenRead(asarPath)) {
                byte[] buf = new byte[size];
                ReadExactAt(fs, buf, (int)size, baseOffset + offset);
                return buf;
            }
        }

        public static string IntegrityJson(byte[] content) {
            using (var sha = SHA256.Create()) {
                var blocks = new List<string>();
                int BLOCK = 4194304;
                for (int off = 0; off < content.Length; off += BLOCK) {
                    int n = Math.Min(BLOCK, content.Length - off);
                    blocks.Add(HashHex(sha, content, off, n));
                }
                string hash = HashHex(sha, content, 0, content.Length);
                var sb = new StringBuilder();
                sb.Append("{\"algorithm\":\"SHA256\",\"hash\":\"").Append(hash)
                  .Append("\",\"blockSize\":4194304,\"blocks\":[");
                for (int i = 0; i < blocks.Count; i++) {
                    if (i > 0) sb.Append(',');
                    sb.Append('"').Append(blocks[i]).Append('"');
                }
                sb.Append("]}");
                return sb.ToString();
            }
        }

        static string HashHex(SHA256 sha, byte[] data, int off, int count) {
            var h = sha.ComputeHash(data, off, count);
            var sb = new StringBuilder(h.Length * 2);
            foreach (byte b in h) sb.Append(b.ToString("x2"));
            return sb.ToString();
        }

        public static string EntryJson(long size, long offset, byte[] content) {
            return "{\"size\":" + size + ",\"offset\":\"" + offset + "\",\"integrity\":" + IntegrityJson(content) + "}";
        }

        public static void WriteModifiedAsar(string inAsar, string outAsar, string newHeaderJson, List<byte[]> appended) {
            byte[] jsonBytes = Encoding.UTF8.GetBytes(newHeaderJson);
            long strLen = jsonBytes.Length;
            int pad = (int)((4 - (strLen % 4)) % 4);
            long payloadSize = 4 + strLen + pad;
            long S2 = 4 + payloadSize;
            long inBase = ReadPickleSize(inAsar) + 8;
            long inFileLength = new FileInfo(inAsar).Length;

            using (FileStream inFs = File.OpenRead(inAsar))
            using (FileStream outFs = File.Create(outAsar)) {
                byte[] head = new byte[16];
                WriteU32(head, 0, 4);
                WriteU32(head, 4, S2);
                WriteU32(head, 8, payloadSize);
                WriteU32(head, 12, strLen);
                outFs.Write(head, 0, 16);
                outFs.Write(jsonBytes, 0, jsonBytes.Length);
                if (pad > 0) outFs.Write(new byte[4], 0, pad);
                inFs.Seek(inBase, SeekOrigin.Begin);
                byte[] buf = new byte[4 * 1024 * 1024];
                long remaining = inFileLength - inBase;
                int n;
                while (remaining > 0 && (n = inFs.Read(buf, 0, (int)Math.Min(buf.Length, remaining))) > 0) {
                    outFs.Write(buf, 0, n);
                    remaining -= n;
                }
                foreach (var c in appended) outFs.Write(c, 0, c.Length);
            }
        }

        static long ReadPickleSize(string path) {
            using (FileStream fs = File.OpenRead(path)) {
                byte[] head = new byte[16];
                ReadExact(fs, head, 16);
                return BitConverter.ToUInt32(head, 4);
            }
        }

        static int IndexOf(byte[] haystack, byte[] needle, int start) {
            for (int i = start; i <= haystack.Length - needle.Length; i++) {
                int j = 0;
                for (; j < needle.Length; j++) if (haystack[i + j] != needle[j]) break;
                if (j == needle.Length) return i;
            }
            return -1;
        }

        static void ReadExact(FileStream fs, byte[] buf, int count) {
            int read = 0;
            while (read < count) {
                int n = fs.Read(buf, read, count - read);
                if (n <= 0) throw new IOException("unexpected EOF");
                read += n;
            }
        }

        static void ReadExactAt(FileStream fs, byte[] buf, int count, long position) {
            fs.Seek(position, SeekOrigin.Begin);
            ReadExact(fs, buf, count);
        }

        static void WriteU32(byte[] buf, int off, long val) {
            buf[off] = (byte)(val & 0xFF);
            buf[off + 1] = (byte)((val >> 8) & 0xFF);
            buf[off + 2] = (byte)((val >> 16) & 0xFF);
            buf[off + 3] = (byte)((val >> 24) & 0xFF);
        }

        public static List<long> FindAll(byte[] data, string pattern) {
            var nb = Encoding.ASCII.GetBytes(pattern);
            var result = new List<long>();
            int i = 0;
            while (true) {
                int p = IndexOf(data, nb, i);
                if (p < 0) break;
                result.Add(p);
                i = p + 1;
            }
            return result;
        }

        public static byte[] ReadAll(string path) { return File.ReadAllBytes(path); }
    }
}
'@ -Language CSharp

function Test-IsV4Layout {
    param([Parameter(Mandatory = $true)][string]$ResourcesPath)
    return (Test-Path -LiteralPath (Join-Path $ResourcesPath "ion-dist.asar") -PathType Leaf)
}

function Backup-V4Files {
    param([Parameter(Mandatory = $true)][string]$ResourcesPath, [Parameter(Mandatory = $true)][string]$ClaudeVersion)

    $claudeExe = Join-Path (Split-Path -Parent $ResourcesPath) "claude.exe"
    $ionAsar = Join-Path $ResourcesPath "ion-dist.asar"
    $appAsar = Join-Path $ResourcesPath "app.asar"
    $markerFile = Join-Path $backupDir "version.txt"

    # 若备份存在但属于旧版本（Claude 已自动更新），作废重建
    if (Test-Path -LiteralPath $markerFile -PathType Leaf) {
        $backedUpVersion = (Get-Content -LiteralPath $markerFile -Raw).Trim()
        if ($backedUpVersion -ne $ClaudeVersion) {
            Write-Host "  检测到 Claude 已从 $backedUpVersion 升级到 $ClaudeVersion，作废旧备份" -ForegroundColor Yellow
            Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    if (Test-Path -LiteralPath (Join-Path $backupDir "ion-dist.asar.orig") -PathType Leaf) {
        Write-Host "  备份已存在（版本 $($ClaudeVersion)），跳过备份"
        return
    }

    [System.IO.Directory]::CreateDirectory($backupDir) | Out-Null
    Grant-WriteAccess -Path $claudeExe
    Grant-WriteAccess -Path $ionAsar
    Grant-WriteAccess -Path $appAsar
    Copy-Item -LiteralPath $claudeExe -Destination (Join-Path $backupDir "claude.exe.orig") -Force
    Copy-Item -LiteralPath $ionAsar -Destination (Join-Path $backupDir "ion-dist.asar.orig") -Force
    Copy-Item -LiteralPath $appAsar -Destination (Join-Path $backupDir "app.asar.orig") -Force
    Set-Content -LiteralPath $markerFile -Value $ClaudeVersion -Encoding ASCII
    Write-Host "  已备份 claude.exe / ion-dist.asar / app.asar（版本 $ClaudeVersion）"
}

function Restore-V4Files {
    Write-Host "  从备份还原 claude.exe / ion-dist.asar / app.asar..."
    foreach ($f in @("claude.exe.orig", "ion-dist.asar.orig", "app.asar.orig")) {
        $src = Join-Path $backupDir $f
        if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw "备份缺失: $src" }
    }
    $resolved = Resolve-ClaudeResources
    $appDir = Split-Path -Parent $resolved.ResourcesPath
    $pairs = @(
        @{ Src = "claude.exe.orig"; Dst = (Join-Path $appDir "claude.exe") },
        @{ Src = "ion-dist.asar.orig"; Dst = (Join-Path $resolved.ResourcesPath "ion-dist.asar") },
        @{ Src = "app.asar.orig"; Dst = (Join-Path $resolved.ResourcesPath "app.asar") }
    )
    foreach ($p in $pairs) {
        Grant-WriteAccess -Path $p.Dst
        Copy-Item -LiteralPath (Join-Path $backupDir $p.Src) -Destination $p.Dst -Force
        Write-Host "  还原: $(Split-Path $p.Dst -Leaf)"
    }
    Remove-Item -LiteralPath $backupDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host "  备份已清理"
}

function Invoke-V4AsarSurgery {
    param(
        [Parameter(Mandatory = $true)][string]$AsarPath,
        [Parameter(Mandatory = $true)][hashtable]$Patterns,
        [Parameter(Mandatory = $true)][hashtable]$Additions,  # entryPath -> content bytes
        [Parameter(Mandatory = $true)][string]$OutAsar
    )

    $hdr = [ClaudeLangPack.AsarTool]::ReadHeader($AsarPath)
    $json = $hdr.Json
    $appended = New-Object System.Collections.Generic.List[byte[]]
    $appendOffset = $hdr.FileSize - $hdr.BaseOffset

    $data = [ClaudeLangPack.AsarTool]::ReadAll($AsarPath)

    # 第一遍：把每个模式归组到其所在条目（同一 asar 条目内的多个模式必须合并处理，
    # 否则第一个补丁替换条目后，其余模式将无法在 header 中重新定位）
    $groups = @{}
    foreach ($pat in $Patterns.Keys) {
        $positions = [ClaudeLangPack.AsarTool]::FindAll($data, $pat)
        if ($positions.Count -eq 0) {
            Write-Host "  [提示] 未找到模式（已补丁或格式不同，跳过）: $($pat.Substring(0, [Math]::Min(40, $pat.Length)))..." -ForegroundColor DarkGray
            continue
        }
        # 同一模式可能出现在多个条目里：5.x 起渲染包把语言清单复制进多个 chunk
        # （登录页 / shared-130 的语言解析器 / shared-25 的语言校验器），
        # 只补第一处会导致应用仍回退英文，因此必须逐条目全部补丁。
        $done = @{}
        $hits = 0
        foreach ($pos in $positions) {
            $targetRel = [long]$pos - $hdr.BaseOffset
            $range = [ClaudeLangPack.AsarTool]::FindEntryByDataOffset($json, $targetRel)
            if (-not $range) { throw "无法定位包含语言列表的条目" }
            $key = "$($range[0])"
            if ($done.ContainsKey($key)) { continue }
            $done[$key] = $true
            $hits++
            if (-not $groups.ContainsKey($key)) {
                $groups[$key] = @{ Rel = $targetRel; Patches = @() }
            }
            $groups[$key].Patches += , @($pat, $Patterns[$pat])
        }
        Write-Host "  模式命中 $hits 个条目: $($pat.Substring(0, [Math]::Min(40, $pat.Length)))..." -ForegroundColor DarkGray
    }
    if ($groups.Count -eq 0) {
        Write-Host "  [警告] 所有语言列表模式均未命中，界面可能仍是英文" -ForegroundColor Yellow
    }

    # 第二遍：逐条目提取、统一替换、写回（定位始终基于当前 $json，容忍替换造成的位移）
    foreach ($key in $groups.Keys) {
        $g = $groups[$key]
        $range = [ClaudeLangPack.AsarTool]::FindEntryByDataOffset($json, $g.Rel)
        if (-not $range) { throw "无法定位包含语言列表的条目" }
        $entryJson = $json.Substring($range[0], $range[1] - $range[0])
        if ($entryJson -notmatch '"size":(\d+),"offset":"(\d+)"') { throw "无法解析条目" }
        $size = [long]$Matches[1]; $off = [long]$Matches[2]
        $content = [ClaudeLangPack.AsarTool]::ExtractEntry($AsarPath, $hdr.BaseOffset, $off, $size)
        $text = [System.Text.Encoding]::UTF8.GetString($content)
        foreach ($p in $g.Patches) {
            $text = $text.Replace($p[0], $p[1])
        }
        $patched = [System.Text.Encoding]::UTF8.GetBytes($text)
        $newEntry = [ClaudeLangPack.AsarTool]::EntryJson($patched.Length, $appendOffset, $patched)
        $json = $json.Remove($range[0], $range[1] - $range[0]).Insert($range[0], $newEntry)
        $appended.Add($patched)
        $appendOffset += $patched.Length
    }

    foreach ($entryPath in $Additions.Keys) {
        $content = $Additions[$entryPath]
        $entry = [ClaudeLangPack.AsarTool]::EntryJson($content.Length, $appendOffset, $content)
        $parts = $entryPath.Split('/')
        $name = $parts[-1]
        # 逐级定位父目录的 files 对象（尊重嵌套层级），把新条目插到最内层
        $pos = [ClaudeLangPack.AsarTool]::LocateDirInsertPos($json, $entryPath)
        $json = $json.Insert($pos, '"' + $name + '":' + $entry + ',')
        $appendOffset += $content.Length
        $appended.Add($content)
    }

    [ClaudeLangPack.AsarTool]::WriteModifiedAsar($AsarPath, $OutAsar, $json, $appended)
}

function Install-LanguagePackV4 {
    Write-Host ""
    Write-Host "=== Claude Desktop 4.x 中文语言包安装（asar 模式） ==="
    Write-Host ""

    $totalSteps = 6

    Write-Host ""
    Write-Host "[1/$totalSteps] 查找 Claude Desktop..."
    $resolved = Resolve-ClaudeResources
    Write-Host "  Claude: $($resolved.ClaudePath)"
    Write-Host "  版本:  $($resolved.Version)"

    $required = Get-RequiredTranslationFiles -InstalledVersion $resolved.Version

    foreach ($item in $required) {
        if (-not (Test-Path -LiteralPath $item.Path -PathType Leaf)) {
            # frame-shell 为 5.x 起的可选翻译，旧版本目录没有时不报错
            if ($item.Name -eq "frame-shell") { continue }
            throw "缺少翻译文件: $($item.Path)"
        }
    }
    Write-Host "  翻译文件: OK"

    Write-Host ""
    Write-Host "[2/$totalSteps] 备份原始文件..."
    Backup-V4Files -ResourcesPath $resolved.ResourcesPath -ClaudeVersion $resolved.Version

    Write-Host ""
    Write-Host "[3/$totalSteps] 还原到原始状态（保证幂等）..."
    Restore-V4FilesKeepBackup
    # 还原后重新解析路径
    $resolved = Resolve-ClaudeResources

    Write-Host ""
    Write-Host "[4/$totalSteps] 禁用 asar 完整性校验（fuse 补丁）..."
    $claudeExe = Join-Path (Split-Path -Parent $resolved.ResourcesPath) "claude.exe"
    Grant-WriteAccess -Path $claudeExe
    $fuseResult = [ClaudeLangPack.AsarTool]::PatchFuse($claudeExe)
    switch ($fuseResult) {
        "patched" { Write-Host "  fuse 已禁用" }
        "already" { Write-Host "  fuse 已是禁用状态" }
        default   { Write-Host "  [警告] fuse 状态异常: $fuseResult（继续尝试）" -ForegroundColor Yellow }
    }

    Write-Host ""
    Write-Host "[5/$totalSteps] 注入翻译与语言注册（修改 ion-dist.asar / app.asar）..."
    try {
        $ionAsar = Join-Path $resolved.ResourcesPath "ion-dist.asar"
        $appAsar = Join-Path $resolved.ResourcesPath "app.asar"
        Grant-WriteAccess -Path $ionAsar
        Grant-WriteAccess -Path $appAsar

        $zhContent = [System.IO.File]::ReadAllBytes(($required | Where-Object Name -eq "ion-dist").Path)
        $dynContent = [System.IO.File]::ReadAllBytes(($required | Where-Object Name -eq "dynamic").Path)
        $shellZh = [System.IO.File]::ReadAllBytes(($required | Where-Object Name -eq "desktop-shell").Path)

        # frame-shell（5.x 起的工件/代码预览面板）：存在翻译文件且 asar 中确有该面板时才处理
        # 5.x：frame-shell.html 与其 i18n 在 app.asar（resources/frame/shell/i18n/frame-shell/）
        # 18.x：迁移到 ion-dist.asar（i18n/frame-shell/），白名单 meta 标签随之移动
        $frameShellZh = $null
        $frameShellItem = $required | Where-Object Name -eq "frame-shell"
        if ($frameShellItem -and (Test-Path -LiteralPath $frameShellItem.Path -PathType Leaf)) {
            $frameShellZh = [System.IO.File]::ReadAllBytes($frameShellItem.Path)
            $ionHeaderJson = [ClaudeLangPack.AsarTool]::ReadHeader($ionAsar).Json
            if ($ionHeaderJson.Contains('"frame-shell":{"files":{')) {
                $frameShellTarget = "ion-dist"
            }
            else {
                $appHeaderJson = [ClaudeLangPack.AsarTool]::ReadHeader($appAsar).Json
                if ($appHeaderJson.Contains('frame-shell.html')) {
                    $frameShellTarget = "app-asar"
                } else {
                    $frameShellTarget = $null
                    Write-Host "  [提示] 当前版本无 frame-shell 面板，跳过其翻译" -ForegroundColor DarkGray
                }
            }
        }

        # ion-dist.asar：语言数组 + 对象映射 + 显示名表补丁，注入 i18n/zh-CN.json 与 dynamic
        # 说明：渲染包把「应用语言清单」复制进多个 chunk，Invoke-V4AsarSurgery
        # 会对每个命中的条目分别打补丁（缺一个都会导致启动时回退 en-US）。
        $ionPatterns = @{
            '["en-US","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID"]' = '["en-US","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID","zh-CN"]';
            ',"id-ID":"id"}' = ',"id-ID":"id","zh-CN":"zh"}';
            # 语言显示名表（设置页语言选项文字）：用 \u 转义写入，避免脚本编码差异
            '"id-ID":{name:"Indonesian (Indonesia)",localName:"Indonesia (Indonesia)"}};function t(' = '"id-ID":{name:"Indonesian (Indonesia)",localName:"Indonesia (Indonesia)"},"zh-CN":{name:"Chinese (Simplified)",localName:"中文（简体）"}};function t('
        }
        $ionAdditions = @{
            "i18n/zh-CN.json" = $zhContent;
            "i18n/dynamic/zh-CN.json" = $dynContent
        }

        if ($frameShellTarget -eq "ion-dist") {
            # 18.x：frame-shell i18n 在 ion-dist.asar，白名单在 ion-dist 的 frame-shell.html meta 标签
            # data-catalogs 的哈希为文件内容 SHA256 前 8 位，需动态计算
            $ionHdr = [ClaudeLangPack.AsarTool]::ReadHeader($ionAsar)
            $ionJson = $ionHdr.Json
            $fsRange = [ClaudeLangPack.AsarTool]::FindEntryObject($ionJson, 'frame-shell.html')
            if ($fsRange) {
                $fsEntryJson = $ionJson.Substring($fsRange[0], $fsRange[1] - $fsRange[0])
                if ($fsEntryJson -match '"size":(\d+),"offset":"(\d+)"') {
                    $fsHtml = [System.Text.Encoding]::UTF8.GetString(
                        [ClaudeLangPack.AsarTool]::ExtractEntry($ionAsar, $ionHdr.BaseOffset, [long]$Matches[2], [long]$Matches[1]))
                    $shippedM = [regex]::Match($fsHtml, 'data-shipped="([^"]*)"')
                    $catM = [regex]::Match($fsHtml, 'data-catalogs="([^"]*)"')
                    if ($shippedM.Success -and $shippedM.Groups[1].Value -notlike '*zh-CN*') {
                        $ionPatterns[$shippedM.Value] = 'data-shipped="' + $shippedM.Groups[1].Value + ',zh-CN"'
                    }
                    if ($catM.Success -and $catM.Groups[1].Value -notlike '*zh-CN*') {
                        $sha = [System.Security.Cryptography.SHA256]::Create()
                        $zhHash = ([System.BitConverter]::ToString($sha.ComputeHash($frameShellZh)).Replace('-','').ToLower().Substring(0,8))
                        $sha.Dispose()
                        $ionPatterns[$catM.Value] = 'data-catalogs="' + $catM.Groups[1].Value + ',zh-CN:' + $zhHash + '"'
                    }
                }
            }
            $ionAdditions["i18n/frame-shell/zh-CN.json"] = $frameShellZh
        }

        Invoke-V4AsarSurgery -AsarPath $ionAsar -OutAsar "$ionAsar.new" `
            -Patterns $ionPatterns `
            -Additions $ionAdditions
        Move-Item -LiteralPath "$ionAsar.new" -Destination $ionAsar -Force
        Write-Host "  ion-dist.asar: OK"

        # app.asar：shell 语言白名单 fwt 补丁 + 注入 resources/i18n/zh-CN.json
        $appPatterns = @{ 'id:"id-ID"}' = 'id:"id-ID","zh":"zh-CN"}' }
        $appAdditions = @{ "resources/i18n/zh-CN.json" = $shellZh }
        if ($frameShellTarget -eq "app-asar") {
            # 5.x：frame-shell 的语言白名单在 app.asar 的 frame-shell.html meta 标签中
            # data-catalogs 的 zh-CN 哈希动态计算（文件内容 SHA256 前 8 位）
            $appHdr = [ClaudeLangPack.AsarTool]::ReadHeader($appAsar)
            $appJson = $appHdr.Json
            $fsRange2 = [ClaudeLangPack.AsarTool]::FindEntryObject($appJson, 'frame-shell.html')
            if ($fsRange2) {
                $fsEntryJson2 = $appJson.Substring($fsRange2[0], $fsRange2[1] - $fsRange2[0])
                if ($fsEntryJson2 -match '"size":(\d+),"offset":"(\d+)"') {
                    $fsHtml2 = [System.Text.Encoding]::UTF8.GetString(
                        [ClaudeLangPack.AsarTool]::ExtractEntry($appAsar, $appHdr.BaseOffset, [long]$Matches[2], [long]$Matches[1]))
                    $shippedM2 = [regex]::Match($fsHtml2, 'data-shipped="([^"]*)"')
                    $catM2 = [regex]::Match($fsHtml2, 'data-catalogs="([^"]*)"')
                    if ($shippedM2.Success -and $shippedM2.Groups[1].Value -notlike '*zh-CN*') {
                        $appPatterns[$shippedM2.Value] = 'data-shipped="' + $shippedM2.Groups[1].Value + ',zh-CN"'
                    }
                    if ($catM2.Success -and $catM2.Groups[1].Value -notlike '*zh-CN*') {
                        $sha2 = [System.Security.Cryptography.SHA256]::Create()
                        $zhHash2 = ([System.BitConverter]::ToString($sha2.ComputeHash($frameShellZh)).Replace('-','').ToLower().Substring(0,8))
                        $sha2.Dispose()
                        $appPatterns[$catM2.Value] = 'data-catalogs="' + $catM2.Groups[1].Value + ',zh-CN:' + $zhHash2 + '"'
                    }
                }
            }
            $appAdditions["resources/frame/shell/i18n/frame-shell/zh-CN.json"] = $frameShellZh
        }
        Invoke-V4AsarSurgery -AsarPath $appAsar -OutAsar "$appAsar.new" `
            -Patterns $appPatterns `
            -Additions $appAdditions
        Move-Item -LiteralPath "$appAsar.new" -Destination $appAsar -Force
        Write-Host "  app.asar: OK"
    }
    catch {
        Write-Host "  [错误] asar 修改失败: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "  正在从备份还原..." -ForegroundColor Yellow
        try { Restore-V4FilesKeepBackup } catch {}
        return
    }

    Write-Host ""
    Write-Host "[6/$totalSteps] 更新配置..."
    try {
        Update-Config -Locale "zh-CN" -Version $resolved.Version
        Clear-ClaudeRuntimeCache -Version $resolved.Version
    }
    catch {
        Write-Host "  [错误] 更新配置失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "=== 语言包安装完成 ==="
    if ($NoRestart) {
        Write-Host "请手动重启 Claude Desktop 使更改生效。"
    } else {
        Write-Host ""
        Restart-Claude
    }
}

function Restore-V4FilesKeepBackup {
    # 还原三个文件但保留备份（用于安装前重置，保证幂等）
    $resolved = Resolve-ClaudeResources
    $appDir = Split-Path -Parent $resolved.ResourcesPath
    $pairs = @(
        @{ Src = "claude.exe.orig"; Dst = (Join-Path $appDir "claude.exe") },
        @{ Src = "ion-dist.asar.orig"; Dst = (Join-Path $resolved.ResourcesPath "ion-dist.asar") },
        @{ Src = "app.asar.orig"; Dst = (Join-Path $resolved.ResourcesPath "app.asar") }
    )
    foreach ($p in $pairs) {
        $src = Join-Path $backupDir $p.Src
        if (Test-Path -LiteralPath $src -PathType Leaf) {
            Grant-WriteAccess -Path $p.Dst
            Copy-Item -LiteralPath $src -Destination $p.Dst -Force
        }
    }
}

function Uninstall-LanguagePackV4 {
    Write-Host ""
    Write-Host "=== Claude Desktop 4.x 中文语言包卸载（asar 模式） ==="
    Write-Host ""

    Write-Host "[1/4] 查找 Claude Desktop..."
    $resolved = Resolve-ClaudeResources
    Write-Host "  Claude: $($resolved.ClaudePath)"
    Write-Host "  版本:  $($resolved.Version)"

    Write-Host ""
    Write-Host "[2/4] 检查备份..."
    if (-not (Test-Path -LiteralPath (Join-Path $backupDir "ion-dist.asar.orig") -PathType Leaf)) {
        Write-Host "  [错误] 未找到备份，无法卸载。" -ForegroundColor Red
        Write-Host "  如果 Claude 仍显示中文，请重装 Claude Desktop 恢复。" -ForegroundColor Yellow
        return
    }

    Write-Host ""
    Write-Host "[3/4] 还原原始文件..."
    try { Restore-V4Files } catch {
        Write-Host "  [错误] 还原失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "[4/4] 恢复配置..."
    try {
        Update-Config -Locale "en-US" -Version $resolved.Version
        Clear-ClaudeRuntimeCache -Version $resolved.Version
    }
    catch {
        Write-Host "  [错误] 恢复配置失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "=== 语言包卸载完成 ==="
    if ($NoRestart) {
        Write-Host "请手动重启 Claude Desktop 使更改生效。"
    } else {
        Write-Host ""
        Restart-Claude
    }
}

function Install-LanguagePack {
    Write-Host ""
    Write-Host "=== Claude Desktop 中文语言包安装 ==="
    Write-Host ""

    $totalSteps = 7

    Write-Host ""
    Write-Host "[1/$totalSteps] 关闭 Claude Desktop..."
    Stop-ClaudeProcess

    Write-Host ""
    Write-Host "[2/$totalSteps] 查找 Claude Desktop..."
    $resolved = Resolve-ClaudeResources
    Write-Host "  Claude: $($resolved.ClaudePath)"
    Write-Host "  版本:  $($resolved.Version)"

    $required = Get-RequiredTranslationFiles -InstalledVersion $resolved.Version
    $useHardcodedStrings = (-not $TranslationOnly) -and (Test-UseHardcodedStrings -TranslationVersion $script:ActualTranslationVersion)
    if ($useHardcodedStrings) { Write-Host "  硬编码补丁: 启用" }
    else { Write-Host "  硬编码补丁: 跳过" }

    foreach ($item in $required) {
        if (-not (Test-Path -LiteralPath $item.Path -PathType Leaf)) {
            # frame-shell 为 5.x 起的可选翻译，旧版本目录没有时不报错
            if ($item.Name -eq "frame-shell") { continue }
            throw "缺少翻译文件: $($item.Path)"
        }
        $sizeKb = [math]::Floor((Get-Item -LiteralPath $item.Path).Length / 1KB)
        Write-Host ("  {0}: OK ({1}KB)" -f $item.Name, $sizeKb)
    }

    Write-Host ""
    Write-Host "[3/$totalSteps] 获取写入权限..."
    try {
        $claudeParent = Split-Path -Parent $resolved.ClaudePath
        $appPath = Join-Path $resolved.ClaudePath "app"
        $criticalPaths = @($claudeParent, $resolved.ClaudePath, $appPath, $resolved.ResourcesPath)
        foreach ($path in $criticalPaths) {
            if (Test-Path -LiteralPath $path) {
                & takeown.exe "/f" $path "/a" | Out-Null
                & icacls.exe $path "/grant" "BUILTIN\Administrators:(OI)(CI)(F)" "/c" | Out-Null
            }
        }
        $pathsToGrant = @(
            $resolved.ResourcesPath,
            (Join-Path $resolved.ResourcesPath "ion-dist"),
            (Join-Path $resolved.ResourcesPath "ion-dist\i18n"),
            (Join-Path $resolved.ResourcesPath "ion-dist\i18n\dynamic"),
            (Join-Path $resolved.ResourcesPath "ion-dist\assets"),
            (Join-Path $resolved.ResourcesPath "ion-dist\assets\v1")
        )
        foreach ($path in $pathsToGrant) { Grant-WriteAccess -Path $path }
        $assetsDir = Join-Path $resolved.ResourcesPath "ion-dist\assets\v1"
        if (Test-Path -LiteralPath $assetsDir -PathType Container) {
            Get-ChildItem -LiteralPath $assetsDir -Filter "*.js" -File |
                Where-Object { $_.Length -lt 10MB } |
                ForEach-Object { Grant-WriteAccess -Path $_.FullName }
        }
        Write-Host "  权限处理完成"
    }
    catch {
        Write-Host "  [错误] 获取写入权限失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "[4/$totalSteps] 安装翻译文件..."
    try {
        $targets = @(
            [pscustomobject]@{ Source = $required[0].Path; Target = (Join-Path $resolved.ResourcesPath "ion-dist\i18n\zh-CN.json") },
            [pscustomobject]@{ Source = $required[1].Path; Target = (Join-Path $resolved.ResourcesPath "zh-CN.json") },
            [pscustomobject]@{ Source = $required[2].Path; Target = (Join-Path $resolved.ResourcesPath "ion-dist\i18n\dynamic\zh-CN.json") }
        )
        foreach ($target in $targets) {
            [System.IO.Directory]::CreateDirectory((Split-Path -Parent $target.Target)) | Out-Null
            Copy-Item -LiteralPath $target.Source -Destination $target.Target -Force
            $relativeTarget = $target.Target.Substring($resolved.ResourcesPath.Length).TrimStart("\")
            Write-Host "  $relativeTarget"
        }
    }
    catch {
        Write-Host "  [错误] 安装翻译文件失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "[5/$totalSteps] 注册中文语言..."
    try { [void](Patch-JsLanguage -ResourcesPath $resolved.ResourcesPath) }
    catch {
        Write-Host "  [错误] 注册语言失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "[6/$totalSteps] 处理硬编码字符串..."
    try {
        if ($useHardcodedStrings) { Patch-HardcodedStrings -ResourcesPath $resolved.ResourcesPath }
        else { Write-Host "  当前版本不需要硬编码字符串补丁" }
    }
    catch {
        Write-Host "  [错误] 替换硬编码字符串失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "[7/$totalSteps] 更新配置..."
    try {
        Update-Config -Locale "zh-CN" -Version $resolved.Version
        Clear-ClaudeRuntimeCache -Version $resolved.Version
    }
    catch {
        Write-Host "  [错误] 更新配置失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "=== 语言包安装完成 ==="
    if ($NoRestart) {
        Write-Host "请手动重启 Claude Desktop 使更改生效。"
    } else {
        Write-Host ""
        Restart-Claude
    }
}

function Uninstall-LanguagePack {
    Write-Host ""
    Write-Host "=== Claude Desktop 中文语言包卸载 ==="
    Write-Host ""

    Write-Host "[1/6] 关闭 Claude Desktop..."
    Stop-ClaudeProcess

    Write-Host ""
    Write-Host "[2/6] 查找 Claude Desktop..."
    $resolved = Resolve-ClaudeResources
    Write-Host "  Claude: $($resolved.ClaudePath)"
    Write-Host "  版本:  $($resolved.Version)"
    [void](Get-RequiredTranslationFiles -InstalledVersion $resolved.Version)
    $useHardcodedStrings = Test-UseHardcodedStrings -TranslationVersion $script:ActualTranslationVersion
    if ($useHardcodedStrings) { Write-Host "  硬编码还原: 启用" }
    else { Write-Host "  硬编码还原: 跳过" }

    Write-Host ""
    Write-Host "[3/6] 删除翻译文件..."
    try {
        $claudeParent = Split-Path -Parent $resolved.ClaudePath
        $appPath = Join-Path $resolved.ClaudePath "app"
        $criticalPaths = @($claudeParent, $resolved.ClaudePath, $appPath, $resolved.ResourcesPath)
        foreach ($path in $criticalPaths) {
            if (Test-Path -LiteralPath $path) {
                & takeown.exe "/f" $path "/a" | Out-Null
                & icacls.exe $path "/grant" "BUILTIN\Administrators:(OI)(CI)(F)" "/c" | Out-Null
            }
        }
        foreach ($path in @(
                (Join-Path $resolved.ResourcesPath "ion-dist\i18n\zh-CN.json"),
                (Join-Path $resolved.ResourcesPath "zh-CN.json"),
                (Join-Path $resolved.ResourcesPath "ion-dist\i18n\dynamic\zh-CN.json")
            )) {
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                Grant-WriteAccess -Path $path
                Remove-Item -LiteralPath $path -Force
            }
        }
        Write-Host "  翻译文件已删除"
    }
    catch {
        Write-Host "  [错误] 删除翻译文件失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "[4/6] 恢复语言注册..."
    try { Unpatch-JsLanguage -ResourcesPath $resolved.ResourcesPath }
    catch {
        Write-Host "  [错误] 恢复语言注册失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "[5/6] 还原硬编码字符串..."
    try {
        if ($useHardcodedStrings) { Unpatch-HardcodedStrings -ResourcesPath $resolved.ResourcesPath }
        else { Write-Host "  当前版本不需要还原硬编码字符串" }
    }
    catch {
        Write-Host "  [错误] 还原硬编码字符串失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "[6/6] 恢复配置..."
    try {
        Update-Config -Locale "en-US" -Version $resolved.Version
        Clear-ClaudeRuntimeCache -Version $resolved.Version
    }
    catch {
        Write-Host "  [错误] 恢复配置失败: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    Write-Host ""
    Write-Host "=== 语言包卸载完成 ==="
    if ($NoRestart) {
        Write-Host "请手动重启 Claude Desktop 使更改生效。"
    } else {
        Write-Host ""
        Restart-Claude
    }
}

# ============================================================================
# 交互菜单
# ============================================================================
function Show-Menu {
    param([bool]$IsV4 = $false)
    while ($true) {
        Write-Host ""
        Write-Host "============================================" -ForegroundColor Cyan
        Write-Host "  Claude Desktop 中文语言包" -ForegroundColor Cyan
        Write-Host "============================================" -ForegroundColor Cyan
        Write-Host ""
        Write-Host "  1. 安装语言包"
        Write-Host "  2. 卸载语言包"
        Write-Host "  0. 退出"
        Write-Host ""
        $choice = Read-Host "请选择"

        switch ($choice) {
            "1" {
                $exitCode = 0
                try {
                    if ($IsV4) { Install-LanguagePackV4 } else { Install-LanguagePack }
                }
                catch {
                    Write-Host ""
                    Write-Host "[错误] $($_.Exception.Message)" -ForegroundColor Red
                }
                Write-Host ""
                Write-Host "按任意键返回菜单..." -ForegroundColor DarkGray
                [void]($host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown"))
            }
            "2" {
                $exitCode = 0
                try {
                    if ($IsV4) { Uninstall-LanguagePackV4 } else { Uninstall-LanguagePack }
                }
                catch {
                    Write-Host ""
                    Write-Host "[错误] $($_.Exception.Message)" -ForegroundColor Red
                }
                Write-Host ""
                Write-Host "按任意键返回菜单..." -ForegroundColor DarkGray
                [void]($host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown"))
            }
            "0" { return }
            default {
                Write-Host "  无效选择，请重试" -ForegroundColor Yellow
            }
        }
    }
}

# ============================================================================
# 主流程
# ============================================================================
$scriptArgs = @()
if ($Install) { $scriptArgs += "-Install" }
if ($Uninstall) { $scriptArgs += "-Uninstall" }
if ($TranslationOnly) { $scriptArgs += "-TranslationOnly" }
if ($NoRestart) { $scriptArgs += "-NoRestart" }
if ($PauseAtEnd) { $scriptArgs += "-PauseAtEnd" }

Ensure-Administrator -Arguments $scriptArgs

Expand-Translations

# 4.x（asar 打包）检测
$isV4 = $false
try {
    $resolvedCheck = Resolve-ClaudeResources
    $isV4 = Test-IsV4Layout -ResourcesPath $resolvedCheck.ResourcesPath
} catch {}

try {
    if ($Uninstall) {
        if ($isV4) { Uninstall-LanguagePackV4 } else { Uninstall-LanguagePack }
        Wait-BeforeExit
    }
    elseif ($Install) {
        if ($isV4) { Install-LanguagePackV4 } else { Install-LanguagePack }
        Wait-BeforeExit
    }
    else {
        Show-Menu $isV4
    }
}
catch {
    Write-Host ""
    Write-Host "[错误] $($_.Exception.Message)" -ForegroundColor Red
    Wait-BeforeExit
}
finally {
    Cleanup-TempPack
}
