#Requires -Version 5.1

# tools/Invoke-Lint.ps1 を別の powershell.exe で実行し、終了コードと表示で判定する。
# lefthook の pre-commit と同じく、検査するリポジトリの直下をカレントフォルダにして呼び出す。

BeforeAll {
    Set-StrictMode -Version 3.0
    . (Join-Path -Path $PSScriptRoot -ChildPath 'ShouldOperators.ps1')
    $script:repoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '..')).Path
    $script:lintPath = Join-Path -Path $script:repoRoot -ChildPath 'tools\Invoke-Lint.ps1'
    $script:cleanContent = "#Requires -Version 5.1`n`nSet-StrictMode -Version 3.0`n"
    # gci は既定のルール PSAvoidUsingCmdletAliases が指摘する
    $script:badContent = "#Requires -Version 5.1`n`ngci -Path .`n"

    function script:Invoke-Lint {
        <#
        .SYNOPSIS
            tools/Invoke-Lint.ps1 を別の powershell.exe で実行し、終了コードと表示を返す。
        .PARAMETER WorkingDirectory
            カレントフォルダにするリポジトリの直下。
        .PARAMETER Path
            スクリプトに渡すファイルのパス。省略すると何も渡さない。
        .OUTPUTS
            [PSCustomObject] ExitCode（終了コード）と Output（標準出力と標準エラーを改行でつないだ文字列）。
        #>
        param(
            [Parameter(Mandatory)] [string]$WorkingDirectory,
            [string[]]$Path = @()
        )
        $lintArgument = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $script:lintPath) + $Path
        Push-Location -LiteralPath $WorkingDirectory
        try {
            # 期待どおりの指摘も標準エラーに出ることがある。Stop のままだと、5.1 は 2>&1 で受けた行を例外に変えるため、この呼び出しだけ Continue にする。
            return & {
                $ErrorActionPreference = 'Continue'
                $lines = @(& powershell @lintArgument 2>&1 | ForEach-Object -Process { $_.ToString() })
                [PSCustomObject]@{ ExitCode = $LASTEXITCODE; Output = $lines -join "`n" }
                # 呼び出し元は、戻り値の ExitCode で判定する。
                $global:LASTEXITCODE = 0
            }
        }
        finally {
            Pop-Location
        }
    }

    function script:New-ScriptFile {
        <#
        .SYNOPSIS
            BOM 付き UTF-8 のファイルを作り、そのパスを返す。
        .PARAMETER Path
            作るファイルのパス。途中のフォルダも作る。
        .PARAMETER Content
            ファイルの中身。
        .OUTPUTS
            [string] 作ったファイルのパス。
        #>
        param(
            [Parameter(Mandatory)] [string]$Path,
            [Parameter(Mandatory)] [string]$Content
        )
        $null = New-Item -ItemType Directory -Path (Split-Path -Path $Path -Parent) -Force
        [System.IO.File]::WriteAllText($Path, $Content, [System.Text.UTF8Encoding]::new($true))
        return $Path
    }
}

Describe "tools/Invoke-Lint.ps1" {

    Context "ファイルを指定したとき" {

        It "指摘が無ければ、終了コード 0 で終わる" {
            $clean = New-ScriptFile -Path (Join-Path -Path $TestDrive -ChildPath 'clean.ps1') -Content $script:cleanContent

            $result = Invoke-Lint -WorkingDirectory $script:repoRoot -Path $clean

            $result.ExitCode | Should -BeExactly 0
        }

        It "指摘のあるファイルが 1 つでもあれば、ルール名を表示して終了コード 1 で終わる" {
            $clean = New-ScriptFile -Path (Join-Path -Path $TestDrive -ChildPath 'clean.ps1') -Content $script:cleanContent
            $bad = New-ScriptFile -Path (Join-Path -Path $TestDrive -ChildPath 'bad.ps1') -Content $script:badContent

            $result = Invoke-Lint -WorkingDirectory $script:repoRoot -Path $clean, $bad

            $result.ExitCode | Should -BeExactly 1
            $result.Output | Should -MatchExactly 'PSAvoidUsingCmdletAliases'
        }

        It "構文エラーのあるファイルは、指摘として終了コード 1 で終わる" {
            $broken = New-ScriptFile -Path (Join-Path -Path $TestDrive -ChildPath 'broken.ps1') -Content "#Requires -Version 5.1`n`nif (`$true) {`n"

            $result = Invoke-Lint -WorkingDirectory $script:repoRoot -Path $broken

            $result.ExitCode | Should -BeExactly 1
            $result.Output | Should -MatchExactly 'ParseError'
        }
    }

    Context "ファイルを指定しないとき" {

        BeforeAll {
            # 設定ファイルとカスタムルールだけを持つ git のリポジトリを作る
            $script:fixtureRoot = Join-Path -Path $TestDrive -ChildPath 'repo'
            $null = New-Item -ItemType Directory -Path (Join-Path -Path $script:fixtureRoot -ChildPath 'tools') -Force
            Copy-Item -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath 'PSScriptAnalyzerSettings.psd1') -Destination $script:fixtureRoot
            Copy-Item -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath 'tools\PSScriptAnalyzerRules') -Destination (Join-Path -Path $script:fixtureRoot -ChildPath 'tools') -Recurse
            git -C $script:fixtureRoot init --quiet
            if ($LASTEXITCODE -ne 0) { throw "git init failed: $LASTEXITCODE" }
            [System.IO.File]::WriteAllText((Join-Path -Path $script:fixtureRoot -ChildPath '.gitignore'), "ignored/`n")
        }

        It "Git が無視しないファイルは、git add する前でも検査する" {
            $null = New-ScriptFile -Path (Join-Path -Path $script:fixtureRoot -ChildPath 'untracked\bad.ps1') -Content $script:badContent

            $result = Invoke-Lint -WorkingDirectory $script:fixtureRoot

            $result.ExitCode | Should -BeExactly 1
            $result.Output | Should -MatchExactly 'bad\.ps1'
            Remove-Item -LiteralPath (Join-Path -Path $script:fixtureRoot -ChildPath 'untracked') -Recurse
        }

        It "Git が無視するファイルは検査しない" {
            $null = New-ScriptFile -Path (Join-Path -Path $script:fixtureRoot -ChildPath 'ignored\bad.ps1') -Content $script:badContent

            $result = Invoke-Lint -WorkingDirectory $script:fixtureRoot

            $result.ExitCode | Should -BeExactly 0
        }
    }
}
