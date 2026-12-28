#Requires -Version 5.1

# ワークフローの誤りは、push して CI が動くまで気付けない。
# 文字化けのように、CI が失敗しても原因が分かりにくい誤りもあるため、手元のテストで検出する。

BeforeAll {
    Set-StrictMode -Version 3.0
    . (Join-Path -Path $PSScriptRoot -ChildPath 'ShouldOperators.ps1')
    $script:repoRoot = (Resolve-Path -Path (Join-Path -Path $PSScriptRoot -ChildPath '..')).Path

    function Get-RunStep {
        <#
        .SYNOPSIS
            ワークフローから、run: を持つステップをすべて返す。
        .DESCRIPTION
            Windows PowerShell 5.1 には YAML の解析器が無いため、字下げからステップの範囲を決めます。
        .OUTPUTS
            [PSCustomObject[]] Location（ファイル名と run: の行番号）/ Shell（shell: の値。無ければ $null）/ Script（run: の内容）
        #>
        foreach ($file in Get-ChildItem -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath '.github\workflows') -Filter *.yml -File -ErrorAction Stop) {
            $lines = @(Get-Content -LiteralPath $file.FullName -Encoding UTF8)
            for ($runIndex = 0; $runIndex -lt $lines.Count; $runIndex++) {
                if ($lines[$runIndex] -cnotmatch '^(?<Indent>\s*(?:- )?)run:(?<Inline>.*)$') { continue }
                $keyIndent = $Matches['Indent'].Length
                $scriptLines = @($Matches['Inline'])

                # ステップは「- 」の行で始まり、キーより浅い字下げの行の前で終わる。
                $first = $runIndex
                while ($first -gt 0 -and $lines[$first] -cnotmatch "^\s{$($keyIndent - 2)}- ") { $first-- }
                $last = $runIndex
                while ($last + 1 -lt $lines.Count -and $lines[$last + 1] -cmatch "^(\s{$keyIndent}|\s*$)") { $last++ }

                for ($lineIndex = $runIndex + 1; $lineIndex -le $last -and $lines[$lineIndex] -cmatch "^(\s{$($keyIndent + 1)}|\s*$)"; $lineIndex++) {
                    $scriptLines += $lines[$lineIndex]
                }

                $shell = $null
                foreach ($line in $lines[$first..$last]) {
                    if ($line -cmatch "^(?:\s{$keyIndent}|\s{$($keyIndent - 2)}- )shell:\s*(?<Shell>\S+)") { $shell = $Matches['Shell'] }
                }
                [PSCustomObject]@{ Location = '{0}:{1}' -f $file.Name, ($runIndex + 1); Shell = $shell; Script = $scriptLines -join "`n" }
            }
        }
    }

    function Get-ModuleVersionUse {
        <#
        .SYNOPSIS
            テキストから、モジュールの名前とバージョンを指定している箇所をすべて返す。
        .PARAMETER Text
            調べるテキスト。
        .PARAMETER Location
            結果に付ける、テキストの場所。
        .OUTPUTS
            [PSCustomObject[]] Location / Name / Version
        #>
        param([string]$Text, [string]$Location)
        foreach ($match in [regex]::Matches($Text, '(?:Import|Install)-Module (?:-Name )?(?<Name>[\w.]+)[^\r\n]*? -RequiredVersion (?<Version>\d[\d.]*|\$want)')) {
            $version = $match.Groups['Version'].Value
            if ($version -ceq '$want') { $version = [regex]::Match($Text, "\[version\]'(?<Version>[\d.]+)'").Groups['Version'].Value }
            [PSCustomObject]@{ Location = $Location; Name = $match.Groups['Name'].Value; Version = $version }
        }
    }
}

Describe "ワークフロー" {

    BeforeAll {
        $script:steps = @(Get-RunStep)
    }

    It "検査対象が 0 件になっていない" {
        # ステップの取得方法が壊れると、この Describe が無条件に成功するため。
        $workflowText = @(Get-ChildItem -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath '.github\workflows') -Filter *.yml -File |
                ForEach-Object -Process { Get-Content -LiteralPath $_.FullName -Raw -Encoding UTF8 }) -join "`n"

        $script:steps.Count | Should -BeGreaterThan 0
        $script:steps.Count | Should -BeExactly ([regex]::Matches($workflowText, '(?m)^\s*(?:- )?run:')).Count
    }

    It "run: の中に ASCII 以外の文字を書かない" {
        # runner は run: の内容を BOM なしの UTF-8 で一時 .ps1 に書き出し、5.1 はそれを ANSI として読むため、文字化けする。
        $violations = @($script:steps | Where-Object -FilterScript { $_.Script -cmatch '[^\x00-\x7F]' } | ForEach-Object -MemberName Location)

        $violations -join ', ' | Should -BeNullOrEmpty
    }

    It "run: を持つステップは shell: powershell を指定する" {
        # 省略すると pwsh（PowerShell 7）で動き、利用者と同じ 5.1 での動作を確認できないため。
        $violations = @($script:steps | Where-Object -FilterScript { $_.Shell -cne 'powershell' } | ForEach-Object -MemberName Location)

        $violations -join ', ' | Should -BeNullOrEmpty
    }

    It "モジュールのバージョンは、CONTRIBUTING.md の「開発環境」の表と一致する" {
        # 手元と CI でバージョンが異なると、片方だけで失敗する。
        $contributing = Get-Content -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath 'CONTRIBUTING.md') -Raw -Encoding UTF8
        $expected = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
        foreach ($match in [regex]::Matches($contributing, '(?m)^\| (?<Name>[\w.]+) \| (?<Version>\d+\.\d+\.\d+) \|')) {
            $expected[$match.Groups['Name'].Value] = $match.Groups['Version'].Value
        }

        $uses = @(
            $script:steps | ForEach-Object -Process { Get-ModuleVersionUse -Text $_.Script -Location $_.Location }
            foreach ($relativePath in @('CONTRIBUTING.md', 'tools\Invoke-Lint.ps1', 'tests\CodingRules.Tests.ps1')) {
                Get-ModuleVersionUse -Text (Get-Content -LiteralPath (Join-Path -Path $script:repoRoot -ChildPath $relativePath) -Raw -Encoding UTF8) -Location $relativePath
            }
        )
        $violations = @($uses | Where-Object -FilterScript { -not $expected.ContainsKey($_.Name) -or $expected[$_.Name] -cne $_.Version } |
                ForEach-Object -Process { '{0} {1} {2}' -f $_.Location, $_.Name, $_.Version })

        $uses.Count | Should -BeGreaterThan 0
        $violations -join ', ' | Should -BeNullOrEmpty
    }
}
