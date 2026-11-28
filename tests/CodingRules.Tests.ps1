#Requires -Version 5.1

# 決まりそのものの検査は PSScriptAnalyzer が行う（CI の lint ジョブと、VS Code の PowerShell 拡張）。
# ここでは、各ルールが違反を検出し、規約に従った書き方は検出しないことを確認する。
# ルールが壊れて何も検出しなくなると、リポジトリ全体の検査が無条件に成功するため。
#
# 各ルールに、違反の行と決まりを守った行を並べた短いスクリプトを渡し、指摘された行番号を比較する。
# スクリプトはファイルに書き出して -Path で渡す。-ScriptDefinition で渡すと、同じ指摘が 2 回ずつ返る。

BeforeAll {
    Set-StrictMode -Version 3.0
    Import-Module -Name PSScriptAnalyzer -RequiredVersion 1.25.0
    $script:repoRoot = (Resolve-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath '..')).Path
    $script:rulePath = Join-Path -Path $script:repoRoot -ChildPath 'tools\PSScriptAnalyzerRules\CodingRules.psm1'

    function script:Get-FindingLine {
        <#
        .SYNOPSIS
            1 つのルールだけを実行し、指摘された行番号を返す。
        .PARAMETER Rule
            ルール名（Measure- を除いた部分）。
        .PARAMETER Line
            検査するスクリプトの行。
        #>
        param(
            [Parameter(Mandatory)] [string]$Rule,
            [Parameter(Mandatory)] [AllowEmptyString()] [string[]]$Line
        )
        $probePath = Join-Path -Path $TestDrive -ChildPath "$Rule.ps1"
        [System.IO.File]::WriteAllText($probePath, ($Line -join "`n") + "`n", [System.Text.UTF8Encoding]::new($true))
        $findings = @(Invoke-ScriptAnalyzer -Path $probePath -CustomRulePath $script:rulePath -IncludeRule "Measure-$Rule")
        return @($findings | ForEach-Object -Process { $_.Line })
    }
}

Describe "設定ファイル" {

    It "カスタムルールと既定のルールの両方を読み込む" {
        # カスタムルールの読み込みに失敗すると、指摘が 0 件のまま成功する。
        # 相対パスはカレントフォルダから解決されるため、CI と同じくリポジトリの直下で実行する。
        $probePath = Join-Path -Path $TestDrive -ChildPath 'settings-probe.ps1'
        [System.IO.File]::WriteAllText($probePath, "`$left -eq `$right`ngci`n", [System.Text.UTF8Encoding]::new($true))
        Push-Location -LiteralPath $script:repoRoot
        try {
            $ruleNames = @(Invoke-ScriptAnalyzer -Path $probePath -Settings .\PSScriptAnalyzerSettings.psd1 | ForEach-Object -Process { $_.RuleName })
        }
        finally {
            Pop-Location
        }

        ($ruleNames -ccontains 'ImplicitCaseComparison') | Should -BeTrue
        ($ruleNames -ccontains 'PSAvoidUsingCmdletAliases') | Should -BeTrue
    }
}

Describe "カスタムルール" {

    It "AvoidLineContinuation: バッククォートの行継続を検出する" {
        Get-FindingLine -Rule AvoidLineContinuation -Line @(
            'Get-Item -Path x `'
            '    -Force'
            '$splat = @{ Path = ''x'' }'
            'Get-Item @splat'
        ) | Should -BeExactly @(1)
    }

    It "AvoidSingleLetterVariable: 1 文字の変数名を検出し、自動変数は検出しない" {
        Get-FindingLine -Rule AvoidSingleLetterVariable -Line @(
            '$p = 1'
            '$name = 1'
            '$items | ForEach-Object -Process { $_ }'
        ) | Should -BeExactly @(1)
    }

    It "AvoidBoolParameter: [bool] の引数を検出し、[switch] は検出しない" {
        Get-FindingLine -Rule AvoidBoolParameter -Line @(
            'function Test-Flag { param([bool]$Flag) }'
            'function Test-Switch { param([switch]$Flag) }'
        ) | Should -BeExactly @(1)
    }

    It "AvoidPositionalArgument: 位置指定の引数を検出する" {
        Get-FindingLine -Rule AvoidPositionalArgument -Line @(
            'function Test-Probe { param([string]$Key, [switch]$Flag, [string]$Other) }'
            'Test-Probe -Flag positional'
            'Test-Probe -Key named -Other named'
            'Join-Path $left $right'
            'Join-Path -Path $left -ChildPath $right'
            'powershell.exe -NoProfile -Command "1"'
            'It "name" { }'
        ) | Should -BeExactly @(2, 4, 4)
    }

    It "AvoidPositionalArgument: TextDiff の非公開の関数の引数も取得する" {
        # テストは InModuleScope の中で非公開の関数を呼び出す。Get-Command では取得できないため、ソースから読み取る。
        Get-FindingLine -Rule AvoidPositionalArgument -Line @(
            'Get-LineSimilarity $left $right'
            'Get-LineSimilarity -Left $left -Right $right'
        ) | Should -BeExactly @(1, 1)
    }

    It "FormatOperatorInMethodArgument: 括弧で囲んでいない -f を検出する" {
        Get-FindingLine -Rule FormatOperatorInMethodArgument -Line @(
            '$list.Add("{0} {1}" -f $first, $second)'
            '$list.Add(("{0} {1}" -f $first, $second))'
        ) | Should -BeExactly @(1)
    }

    It "AvoidStartProcess: Start-Process を検出する" {
        Get-FindingLine -Rule AvoidStartProcess -Line @(
            'Start-Process -FilePath powershell.exe'
            '& powershell.exe -NoProfile -Command "1"'
        ) | Should -BeExactly @(1)
    }

    It "StandaloneScriptHeader: #Requires とヘルプの無いスクリプトを検出する" {
        # param() が 3 行目にあるため、#Requires とヘルプが無いという指摘は 3 行目に報告される。
        Get-FindingLine -Rule StandaloneScriptHeader -Line @(
            '# 説明だけ'
            ''
            'param([string]$Name)'
        ) | Should -BeExactly @(3, 3)
    }

    It "StandaloneScriptHeader: 規約に従ったスクリプトは検出しない" {
        Get-FindingLine -Rule StandaloneScriptHeader -Line @(
            '#Requires -Version 5.1'
            ''
            '<#'
            '.SYNOPSIS'
            '    例。'
            '.PARAMETER Name'
            '    名前。'
            '#>'
            'param([string]$Name)'
        ) | Should -BeNullOrEmpty
    }

    It "ImplicitCaseComparison: c も i も付けていない比較演算子を検出する" {
        Get-FindingLine -Rule ImplicitCaseComparison -Line @(
            '$name -eq ''prd'''
            '$count -eq 0'
            '$name -ceq ''prd'''
            '$hostName -ieq $other'
            '$left -eq $right'
            '$list -contains ''a'''
            '$null -eq $value'
        ) | Should -BeExactly @(1, 5, 6)
    }

    It "InexactShouldOperator: 大文字と小文字を区別しない Should の比較を検出する" {
        Get-FindingLine -Rule InexactShouldOperator -Line @(
            '$value | Should -Be ''x'''
            '$value | Should -BeExactly ''x'''
            '$list | Should -Contain ''x'''
            '($list -ccontains ''x'') | Should -BeTrue'
            '{ throw ''x'' } | Should -Throw ''x'''
            '{ throw ''x'' } | Should -Throw -ExpectedMessage ''x'''
            '{ throw ''x'' } | Should -Throw'
            '{ } | Should -Not -Throw'
            '{ throw ''x'' } | Should -Throw -ExceptionType ([System.ArgumentException])'
        ) | Should -BeExactly @(1, 3, 5, 6)
    }

    It "NativeExitCodeCheck: 直後に `$LASTEXITCODE を確かめないネイティブコマンドを見つける" {
        Get-FindingLine -Rule NativeExitCodeCheck -Line @(
            'git.exe status'
            'Get-Item -Path x'
            '$output = git.exe diff --exit-code'
            'if ($LASTEXITCODE -gt 1) { throw ''x'' }'
            'robocopy.exe source destination'
            '$global:LASTEXITCODE = 0'
            'function Test-Last { git.exe fetch }'
            '$changed = @(git.exe diff --name-only)'
            'if ($LASTEXITCODE -ne 0) { throw ''x'' }'
        ) | Should -BeExactly @(1, 7)
    }

    It "NativeExitCodeCheck: その場で呼ぶスクリプトブロックの最後なら、外側の次の文で確かめてもよい" {
        Get-FindingLine -Rule NativeExitCodeCheck -Line @(
            '$output = & {'
            '    $ErrorActionPreference = ''Continue'''
            '    git.exe status 2>&1'
            '}'
            '$exitCode = $LASTEXITCODE'
            '$filter = { git.exe status }'
            '$exitCode = $LASTEXITCODE'
        ) | Should -BeExactly @(6)
    }

    It "NativeExitCodeCheck: 見つからないコマンド（別のファイルで定義された関数など）はネイティブコマンドとみなさない" {
        Get-FindingLine -Rule NativeExitCodeCheck -Line @(
            'Use-HelperDefinedElsewhere -Name x'
        ) | Should -BeNullOrEmpty
    }

    It "CountOnScalar: @() で囲まないコマンドの結果の .Count を見つける" {
        Get-FindingLine -Rule CountOnScalar -Line @(
            '$items = Get-ChildItem -Path x'
            '$items.Count'
            '$wrapped = @(Get-ChildItem -Path x)'
            '$wrapped.Count'
            '(Get-ChildItem -Path x).Count'
            '@(Get-ChildItem -Path x).Count'
            '$filtered = $wrapped | Where-Object -FilterScript { $_ }'
            '$filtered.Count'
            '$list = [System.Collections.Generic.List[string]]::new()'
            '$list.Count'
            'function Test-Other { $items.Count }'
            '$table = New-Object -TypeName hashtable'
            '$table.Count'
            '$custom = Get-CustomList'
            '$custom.Count'
        ) | Should -BeExactly @(2, 5, 8)
    }

    It "VariableNameCase: 同じ関数の中で大小文字だけが違う変数を見つける" {
        Get-FindingLine -Rule VariableNameCase -Line @(
            '$result = 1'
            '$Result + 1'
            'function Test-Scope { $Result = 2 }'
            '$Null -eq $null'
            '$env:Path + $env:PATH'
            '$convert = { param([string]$Name) $Name }'
            '$name = 1'
        ) | Should -BeExactly @(2)
    }

    It "SuppressionJustification: 理由の無い抑止を見つける" {
        Get-FindingLine -Rule SuppressionJustification -Line @(
            'function Test-Missing {'
            '    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(''PSUseSingularNouns'', '''')]'
            '    param()'
            '}'
            'function Test-Blank {'
            '    [Diagnostics.CodeAnalysis.SuppressMessageAttribute(''PSUseSingularNouns'', '''', Justification = '' '')]'
            '    param()'
            '}'
            'function Test-Given {'
            '    [System.Diagnostics.CodeAnalysis.SuppressMessage(''PSUseSingularNouns'', '''', Justification = ''複数を返す'')]'
            '    param()'
            '}'
        ) | Should -BeExactly @(2, 6)
    }
}
