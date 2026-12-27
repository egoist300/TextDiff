#Requires -Version 5.1

# 決まりそのものの検査は PSScriptAnalyzer が行う（CI の lint ジョブと、VS Code の PowerShell 拡張）。
# ここでは、各ルールが違反を検出し、決まりを守った書き方は検出しないことを確認する。
# ルールが壊れて何も検出しなくなると、リポジトリ全体の検査が無条件に成功するため。
#
# 各ルールに、違反の行と決まりを守った行を並べた短いスクリプトを渡し、指摘された行番号を比較する。
# スクリプトはファイルに書き出して -Path で渡す。-ScriptDefinition で渡すと、同じ指摘が 2 回ずつ返る。

BeforeAll {
    Set-StrictMode -Version 3.0
    Import-Module -Name PSScriptAnalyzer -RequiredVersion 1.25.0
    . (Join-Path -Path $PSScriptRoot -ChildPath 'ShouldOperators.ps1')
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
        .OUTPUTS
            [int[]] 指摘された行番号。指摘が無ければ空。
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
        [System.IO.File]::WriteAllText($probePath, "`$p = 1`ngci`n", [System.Text.UTF8Encoding]::new($true))
        Push-Location -LiteralPath $script:repoRoot
        try {
            $ruleNames = @(Invoke-ScriptAnalyzer -Path $probePath -Settings .\PSScriptAnalyzerSettings.psd1 | ForEach-Object -Process { $_.RuleName })
        }
        finally {
            Pop-Location
        }

        $ruleNames | Should -ContainExactly 'AvoidSingleLetterVariable'
        $ruleNames | Should -ContainExactly 'PSAvoidUsingCmdletAliases'
    }
}

Describe "カスタムルール" {

    It "AvoidLineContinuation: バッククォートの行継続を見つける" {
        Get-FindingLine -Rule AvoidLineContinuation -Line @(
            'Get-Item -Path x `'
            '    -Force'
            '$splat = @{ Path = ''x'' }'
            'Get-Item @splat'
        ) | Should -BeExactly @(1)
    }

    It "AvoidSingleLetterVariable: 1 文字の変数を見つけ、自動変数は見逃す" {
        Get-FindingLine -Rule AvoidSingleLetterVariable -Line @(
            '$p = 1'
            '$name = 1'
            '$items | ForEach-Object -Process { $_ }'
        ) | Should -BeExactly @(1)
    }

    It "AvoidBoolParameter: [bool] の引数を見つけ、[switch] は見逃す" {
        Get-FindingLine -Rule AvoidBoolParameter -Line @(
            'function Test-Flag { param([bool]$Flag) }'
            'function Test-Switch { param([switch]$Flag) }'
        ) | Should -BeExactly @(1)
    }

    It "AvoidPositionalArgument: 位置で渡した引数を見つける" {
        Get-FindingLine -Rule AvoidPositionalArgument -Line @(
            'function Test-Probe { param([string]$Key, [switch]$Flag, [string]$Other) }'
            'Test-Probe -Flag positional'
            'Test-Probe -Key named -Other named'
            'Join-Path $left $right'
            'Join-Path -Path $left -ChildPath $right'
            'robocopy.exe src dst /E'
            'It "name" { }'
        ) | Should -BeExactly @(2, 4, 4)
    }

    It "AvoidPositionalArgument: TextDiff の非公開の関数の引数も引く" {
        # テストは InModuleScope の中で非公開の関数を呼び出す。Get-Command では取得できないため、ソースから読み取る。
        Get-FindingLine -Rule AvoidPositionalArgument -Line @(
            'Get-LineSimilarity $left -Right $right'
            'Get-LineSimilarity -Left $left -Right $right'
        ) | Should -BeExactly @(1)
    }

    It "FormatOperatorInMethodArgument: 括弧の無い -f を見つける" {
        Get-FindingLine -Rule FormatOperatorInMethodArgument -Line @(
            '$list.Add("{0} {1}" -f $first, $second)'
            '$list.Add(("{0} {1}" -f $first, $second))'
        ) | Should -BeExactly @(1)
    }

    It "AvoidStartProcess: Start-Process を見つける" {
        Get-FindingLine -Rule AvoidStartProcess -Line @(
            'Start-Process -FilePath robocopy.exe'
            '& robocopy.exe src dst /E'
        ) | Should -BeExactly @(1)
    }

    It "ScriptVersionHeader: #Requires -Version 5.1 と空行で始まらないスクリプトを見つける" {
        # 宣言が無い
        Get-FindingLine -Rule ScriptVersionHeader -Line @('$name = 1') | Should -BeExactly @(1)
        # 宣言の次が空行ではない
        Get-FindingLine -Rule ScriptVersionHeader -Line @('#Requires -Version 5.1', '$name = 1') | Should -HaveCount 1
        # 宣言が先頭に無い
        Get-FindingLine -Rule ScriptVersionHeader -Line @('# 説明', '#Requires -Version 5.1', '', '$name = 1') | Should -HaveCount 1
        # バージョンが違う
        Get-FindingLine -Rule ScriptVersionHeader -Line @('#Requires -Version 7.0', '', '$name = 1') | Should -HaveCount 1
        # 中身が無い
        Get-FindingLine -Rule ScriptVersionHeader -Line @('') | Should -HaveCount 1
    }

    It "ScriptVersionHeader: 決まりどおりのスクリプトは、入れ子のスクリプトブロックがあっても見逃す" {
        Get-FindingLine -Rule ScriptVersionHeader -Line @(
            '#Requires -Version 5.1'
            ''
            '$block = { 1 }'
        ) | Should -BeNullOrEmpty
    }

    It "ScriptVersionHeader: .psm1 は検査し、データファイルの .psd1 は見逃す" {
        $findingCounts = foreach ($extension in 'psm1', 'psd1') {
            $probePath = Join-Path -Path $TestDrive -ChildPath "header-probe.$extension"
            [System.IO.File]::WriteAllText($probePath, "@{ Name = 1 }`n", [System.Text.UTF8Encoding]::new($true))
            @(Invoke-ScriptAnalyzer -Path $probePath -CustomRulePath $script:rulePath -IncludeRule 'Measure-ScriptVersionHeader').Count
        }

        $findingCounts | Should -BeExactly @(1, 0)
    }

    It "StandaloneScriptHeader: ヘルプの無いスクリプトを見つける" {
        # ヘルプが無いという指摘は、param() のある 3 行目に報告される。
        Get-FindingLine -Rule StandaloneScriptHeader -Line @(
            '# 説明だけ'
            ''
            'param([string]$Name)'
        ) | Should -BeExactly @(3)
    }

    It "StandaloneScriptHeader: 決まりどおりのスクリプトは見逃す" {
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

    It "ImplicitCaseComparison: c も i も付けていない比較を見つける" {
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

    It "SwitchWithoutCaseSensitive: -CaseSensitive の無い switch を見つける" {
        Get-FindingLine -Rule SwitchWithoutCaseSensitive -Line @(
            'switch ($kind) { ''a'' { } }'
            'switch -CaseSensitive ($kind) { ''a'' { } }'
        ) | Should -BeExactly @(1)
    }

    It "ValidateSetIgnoreCase: IgnoreCase = `$false の無い ValidateSet を見つける" {
        Get-FindingLine -Rule ValidateSetIgnoreCase -Line @(
            'function Test-Loose { param([ValidateSet(''a'')] [string]$Kind) }'
            'function Test-Exact { param([ValidateSet(''a'', IgnoreCase = $false)] [string]$Kind) }'
        ) | Should -BeExactly @(1)
    }

    It "CommandWithoutCaseSensitive: -CaseSensitive の無い Sort-Object などを見つける" {
        Get-FindingLine -Rule CommandWithoutCaseSensitive -Line @(
            '$names | Sort-Object -Unique'
            '$names | Sort-Object -CaseSensitive -Unique'
            '$names | sort-object'
        ) | Should -BeExactly @(1, 3)
    }

    It "FileEncodingParameter: -Encoding の無い Get-Content などを見つける" {
        Get-FindingLine -Rule FileEncodingParameter -Line @(
            '$text = Get-Content -LiteralPath $path -Raw'
            '$text = Get-Content -LiteralPath $path -Raw -Encoding UTF8'
            '$text | out-file -FilePath $path'
            'Set-Content @contentArgs'
            'Import-Csv -LiteralPath $path'
        ) | Should -BeExactly @(1, 3, 5)
    }

    It "StringComparisonMethod: 比較の規則を明示していない文字列のメソッドを見つける" {
        Get-FindingLine -Rule StringComparisonMethod -Line @(
            '$text.StartsWith(''x'')'
            '$text.StartsWith(''x'', [System.StringComparison]::Ordinal)'
            '$text.IndexOf(''x'')'
            '$text.IndexOf(''x'', [System.StringComparison]::Ordinal)'
            '[array]::IndexOf(@($list), ''x'')'
            '$text.ToLower()'
            '$text.ToLowerInvariant()'
            '$text.Trim()'
        ) | Should -BeExactly @(1, 3, 6)
    }

    It "PSObjectPropertyIndexer: PSObject.Properties の添字を見つける" {
        Get-FindingLine -Rule PSObjectPropertyIndexer -Line @(
            '$raw.PSObject.Properties[''hosts'']'
            '@($raw.PSObject.Properties | Where-Object -FilterScript { $_.Name -ceq ''hosts'' })'
            'foreach ($property in $raw.PSObject.Properties) { }'
        ) | Should -BeExactly @(1)
    }

    It "IdentifierTableLiteral: @{} に変数のキーで書き込む表を見つけ、スプラッティングの表は見逃す" {
        Get-FindingLine -Rule IdentifierTableLiteral -Line @(
            '$table = @{}'
            '$table[$name] = 1'
            '$splat = @{ Path = ''x'' }'
            '$splat[$key] = 2'
            'Get-Item @splat'
            '$fixed = @{}'
            '$fixed[''Path''] = 3'
            '$exact = New-CaseSensitiveHashtable'
            '$exact[$name] = 4'
            '$ordered = [ordered]@{}'
            '$ordered[$name] = 5'
            '$table.Add($name, 6)'
            '$table.Add(''Fixed'', 7)'
        ) | Should -BeExactly @(2, 11, 12)
    }

    It "AvoidWritingToParameter: 引数で受け取った表への書き込みを見つける" {
        Get-FindingLine -Rule AvoidWritingToParameter -Line @(
            'function Test-Write {'
            '    param([hashtable]$Table, [string]$Name, $Errors)'
            '    $Table[$Name] = 1'
            '    $Table.Add($Name, 2)'
            '    $Errors.Add(''message'')'
            '    $local = New-CaseSensitiveHashtable'
            '    $local[$Name] = 3'
            '    function Test-Inner { param($Other) $Table[$Name] = 4 }'
            '}'
        ) | Should -BeExactly @(3, 4)
    }

    It "InexactShouldOperator: 大小文字を区別しない Should の比較を見つける" {
        Get-FindingLine -Rule InexactShouldOperator -Line @(
            '$value | Should -Be ''x'''
            '$value | Should -BeExactly ''x'''
            '$list | Should -Contain ''x'''
            '$list | Should -ContainExactly ''x'''
            '{ throw ''x'' } | Should -Throw ''x'''
            '{ throw ''x'' } | Should -Throw -ExpectedMessage ''x'''
            '{ throw ''x'' } | Should -Throw'
            '{ } | Should -Not -Throw'
            '{ throw ''x'' } | Should -ThrowExactly ''x'''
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

    It "NativeStderrRedirect: 'Stop' のままネイティブコマンドの stderr をリダイレクトしているのを見つける" {
        Get-FindingLine -Rule NativeStderrRedirect -Line @(
            '$ErrorActionPreference = ''Stop'''
            'git.exe status 2>&1'
            'git.exe status 2>$null'
            'git.exe status'
            'Get-Item -Path x 2>$null'
            '& { $ErrorActionPreference = ''Continue''; git.exe status 2>&1 }'
            'function Test-Inherit { cmd.exe /c ver *> $null }'
        ) | Should -BeExactly @(2, 3, 7)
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
