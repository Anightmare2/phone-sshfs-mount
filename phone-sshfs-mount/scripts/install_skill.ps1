<#
.SYNOPSIS
    把本技能安装到 WorkBuddy 技能目录。

.DESCRIPTION
    将当前仓库中的 phone-sshfs-mount 复制到 %USERPROFILE%\.workbuddy\skills\phone-sshfs-mount，
    使 WorkBuddy 能够识别并调用该技能。

    若目标目录已存在且包含 SKILL.md，默认不覆盖（需显式 -Force）。
    安装前会做一次最小体检：检查关键文件是否存在。

.PARAMETER Force
    覆盖已存在的技能目录。

.PARAMETER Destination
    指定技能安装根目录，默认为 %USERPROFILE%\.workbuddy\skills。

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install_skill.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\install_skill.ps1 -Force
#>
[CmdletBinding()]
param(
    [switch]$Force,
    [string]$Destination = ''
)

$ErrorActionPreference = 'Stop'

function Write-Step { param([string]$Text) Write-Output "==> $Text" }
function Write-Ok   { param([string]$Text) Write-Output "    [OK] $Text" }
function Write-Warn { param([string]$Text) Write-Output "    [!] $Text" }
function Write-Err  { param([string]$Text) Write-Output "    [X] $Text" }
function Write-Line { param([string]$Text = '') Write-Output $Text }

# ---- 定位技能目录 ----
# 本脚本可能位于两种位置：
#   A) <repo>/phone-sshfs-mount/scripts/install_skill.ps1   （仓库根目录结构）
#   B) <repo>/scripts/install_skill.ps1                     （技能目录自身即仓库根）
# 两种都要能正确找到包含 SKILL.md 的技能目录。
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$RepoRoot  = Split-Path -Parent $ScriptDir

$candidates = @(
    (Join-Path $RepoRoot 'phone-sshfs-mount'),
    $RepoRoot
)
$SkillDir = $null
foreach ($c in $candidates) {
    if (Test-Path (Join-Path $c 'SKILL.md')) { $SkillDir = $c; break }
}

if (-not $SkillDir) {
    Write-Err "未找到技能目录（已尝试：$($candidates -join ' | ')）"
    Write-Err '请在仓库根目录下，或技能目录内执行本脚本。'
    exit 1
}

Write-Step '检查源目录'

if (-not (Test-Path $SkillDir)) {
    Write-Err "未找到技能目录：$SkillDir"
    Write-Err '请在仓库根目录下执行本脚本。'
    exit 1
}

# 最小体检：关键文件缺失就没法用
$required = @(
    'SKILL.md',
    'scripts\PhoneMount.ps1',
    'scripts\setup_phone.sh',
    'scripts\ensure_sshd.sh'
)
$missing = @()
foreach ($rel in $required) {
    if (-not (Test-Path (Join-Path $SkillDir $rel))) { $missing += $rel }
}
if ($missing.Count -gt 0) {
    Write-Err ('源目录不完整，缺少：' + ($missing -join ', '))
    exit 1
}
Write-Ok "源目录完整（$($required.Count) 个关键文件齐全）"

# ---- 确定安装位置 ----
if ([string]::IsNullOrWhiteSpace($Destination)) {
    $Destination = Join-Path $env:USERPROFILE '.workbuddy\skills'
}
$Target = Join-Path $Destination 'phone-sshfs-mount'

Write-Step "安装到 $Target"

if (Test-Path $Target) {
    if (-not $Force) {
        Write-Warn '目标目录已存在，未做任何改动。'
        Write-Warn '如需覆盖请加 -Force 参数。'
        Write-Line ''
        Write-Line "    现有版本：$Target"
        Write-Line "    如需先卸载：Remove-Item -Recurse -Force '$Target'"
        exit 0
    }
    Write-Warn '目标已存在，按 -Force 覆盖（旧内容会被替换）'
    Remove-Item -Recurse -Force $Target
}

try {
    Copy-Item -Path $SkillDir -Destination $Target -Recurse -Force
} catch {
    Write-Err "复制失败：$($_.Exception.Message)"
    exit 1
}

# 验证
if (-not (Test-Path (Join-Path $Target 'SKILL.md'))) {
    Write-Err '安装后校验失败：SKILL.md 缺失'
    exit 1
}

$fileCount = (Get-ChildItem -Path $Target -Recurse -File).Count
Write-Ok "安装完成（$fileCount 个文件）"

Write-Line ''
Write-Line '下一步：'
Write-Line '  1) 在 WorkBuddy 中直接说「把手机挂载到电脑」，技能会被自动识别'
Write-Line '  2) 或手动执行环境准备：'
Write-Line "       powershell -NoProfile -ExecutionPolicy Bypass -File `"$Target\scripts\PhoneMount.ps1`" setup"
Write-Line '  3) 手机端部署：把 setup_phone.sh 传到手机执行'
Write-Line ''

exit 0
