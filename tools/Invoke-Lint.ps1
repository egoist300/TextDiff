#Requires -Version 5.1

<#
.SYNOPSIS
    PowerShell のファイルを PSScriptAnalyzer で検査する。
.DESCRIPTION
    リポジトリの直下で実行します。指摘があれば一覧を表示し、終了コード 1 で終了します。
    ファイルを指定しなければ、Git が無視しないすべての .ps1 / .psm1 / .psd1 を検査します。
.PARAMETER Path
    検査するファイルのパス。lefthook の pre-commit は、ステージしたファイルを渡します。
.EXAMPLE
    .\tools\Invoke-Lint.ps1
#>
[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments)] [string[]]$Path
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

if (-not $Path) {
    # Invoke-ScriptAnalyzer -Recurse は除外を指定できず、uv が作る .venv の中のスクリプトも検査するため、Git に一覧を問い合わせる。
    $Path = @(git ls-files --cached --others --exclude-standard -- '*.ps1' '*.psm1' '*.psd1')
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    # 削除をステージしていないファイルも一覧に残る
    $Path = @($Path | Where-Object -FilterScript { Test-Path -LiteralPath $_ -PathType Leaf })
}

# バージョンを指定しないと、インストール済みの最も新しいバージョンが読み込まれるため、CI と同じバージョンに固定する。
Import-Module -Name PSScriptAnalyzer -RequiredVersion 1.25.0
# 設定ファイルはカスタムルールを相対パスで指定しており、カレントフォルダから解決される。
$findings = @(foreach ($file in $Path) { Invoke-ScriptAnalyzer -Path $file -Settings .\PSScriptAnalyzerSettings.psd1 })
if ($findings.Count -gt 0) {
    $findings | Format-Table -Property RuleName, Severity, ScriptName, Line, Message -AutoSize | Out-String -Width 200
    exit 1
}
