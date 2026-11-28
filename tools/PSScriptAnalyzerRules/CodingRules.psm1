#Requires -Version 5.1

Set-StrictMode -Version 3.0

# Pester の構文。名前付きの引数にすると読みにくくなるため、位置指定を許可する。
$script:PesterDsl = @('Describe', 'Context', 'It', 'BeforeAll', 'AfterAll', 'BeforeEach', 'AfterEach', 'BeforeDiscovery', 'Should', 'Mock', 'InModuleScope')

# PSScriptAnalyzer はファイルごとにこのモジュールを読み込み直すため、引数の表はモジュールの変数ではなく AppDomain に置く。
$script:SharedCacheKey = 'TextDiff.CodingRules.CommandParameterCache'
$script:ModuleCacheKey = 'TextDiff.CodingRules.ModuleFunctionCache'
$script:CommandKindCacheKey = 'TextDiff.CodingRules.CommandKindCache'

function ConvertTo-DiagnosticRecord {
    <#
    .SYNOPSIS
        ルールの指摘を、PSScriptAnalyzer が受け取る DiagnosticRecord に変換する。
    .DESCRIPTION
        重大度はすべて Warning にします。
    .PARAMETER RuleName
        ルール名（Measure- を除いた部分）。
    .PARAMETER Message
        指摘の文言。
    .PARAMETER Extent
        指摘する位置。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord])]
    param(
        [Parameter(Mandatory)] [string]$RuleName,
        [Parameter(Mandatory)] [string]$Message,
        [Parameter(Mandatory)] [System.Management.Automation.Language.IScriptExtent]$Extent
    )
    return [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord]@{
        RuleName = $RuleName
        Message  = $Message
        Extent   = $Extent
        Severity = 'Warning'
    }
}

function Find-Node {
    <#
    .SYNOPSIS
        構文木から、指定した型の節をすべて返す。
    .DESCRIPTION
        配列を展開して返します。呼び出し側は foreach か @() で受け取ってください。
    .PARAMETER Ast
        検索する範囲の構文木。
    .PARAMETER Type
        検索する節の型。
    .OUTPUTS
        [System.Management.Automation.Language.Ast[]]
    #>
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.Ast[]])]
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Ast,
        [Parameter(Mandatory)] [type]$Type
    )
    # 検索結果は呼び出しをまたいで再利用しない。再利用すると、リポジトリ全体に実行したときに別のファイルの節が
    # 返った（並行して実行されるルールの呼び出しどうしで干渉したと考えられる）。
    $found = [System.Collections.Generic.List[object]]::new()
    foreach ($node in $Ast.FindAll({ $true }, $true)) {
        if ($Type.IsInstanceOfType($node)) { $found.Add($node) }
    }
    # , を付けないのは、付けると呼び出し側の @() が「配列を 1 つ持つ配列」になるため。
    return $found.ToArray()
}

function Test-FileRoot {
    <#
    .SYNOPSIS
        スクリプトブロックがファイル全体（親の無いブロック）かを返す。
    .DESCRIPTION
        ScriptBlockAst を受け取るルールは、入れ子のスクリプトブロックごとにも呼ばれます。
        毎回検査すると同じ指摘が重複するため、各ルールはこの関数が $true を返すときだけ検査します。
    .PARAMETER ScriptBlockAst
        対象のスクリプトブロック。
    .OUTPUTS
        [bool]
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)
    return $null -eq $ScriptBlockAst.Parent
}

function ConvertFrom-FunctionDefinition {
    <#
    .SYNOPSIS
        関数定義の引数を、{ Name; Aliases; IsSwitch } の配列に変換する。
    .PARAMETER Definition
        関数定義の構文木。
    .OUTPUTS
        [PSCustomObject[]]
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.FunctionDefinitionAst]$Definition)
    $parameterAsts = @()
    if ($null -ne $Definition.Body.ParamBlock) { $parameterAsts = @($Definition.Body.ParamBlock.Parameters) }
    elseif ($null -ne $Definition.Parameters) { $parameterAsts = @($Definition.Parameters) }
    foreach ($parameterAst in $parameterAsts) {
        $isSwitch = $false
        $aliases = [System.Collections.Generic.List[string]]::new()
        foreach ($attribute in $parameterAst.Attributes) {
            if ($attribute -is [System.Management.Automation.Language.TypeConstraintAst] -and $attribute.TypeName.Name -ieq 'switch') { $isSwitch = $true }
            if ($attribute -is [System.Management.Automation.Language.AttributeAst] -and $attribute.TypeName.Name -ieq 'Alias') {
                foreach ($aliasArgument in $attribute.PositionalArguments) { $aliases.Add($aliasArgument.Value) }
            }
        }
        [PSCustomObject]@{ Name = $parameterAst.Name.VariablePath.UserPath; Aliases = $aliases.ToArray(); IsSwitch = $isSwitch }
    }
}

function Get-FunctionNameWithoutScope {
    <#
    .SYNOPSIS
        関数名から script: などのスコープ修飾を除去する。
    .PARAMETER Name
        関数定義に書かれた名前。
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string]$Name)
    return ($Name -ireplace '^(script|global|local):', '')
}

function Get-SharedCommandTable {
    <#
    .SYNOPSIS
        Get-Command で取得したコマンド（コマンドレットなど）の引数の一覧を保持する表を返す。
    .DESCRIPTION
        表はプロセスの中で 1 つだけ作り、AppDomain に置いて共有します。
        Get-Command で取得したコマンドの引数は、プロセスが続く限り変化しないためです。
        コマンド名は大文字と小文字を区別しないため、キーの大文字と小文字を区別しない表を返します。
        並行して実行されるルールの呼び出しから共有されるため、ConcurrentDictionary で返します。
    .OUTPUTS
        [System.Collections.Concurrent.ConcurrentDictionary[string, object]]
    #>
    # PSScriptAnalyzer は return , の戻り値を Object[] とみなすが、呼び出し側には , で包んだ値がそのまま届く。
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '', Justification = 'return , で包んだ値は、そのまま 1 つの値として呼び出し側に届く')]
    [CmdletBinding()]
    [OutputType([System.Collections.Concurrent.ConcurrentDictionary[string, object]])]
    param()
    $table = [System.AppDomain]::CurrentDomain.GetData($script:SharedCacheKey)
    if ($null -eq $table) {
        $table = [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
        [System.AppDomain]::CurrentDomain.SetData($script:SharedCacheKey, $table)
    }
    return , $table
}

function Get-ModuleFunctionTable {
    <#
    .SYNOPSIS
        TextDiff モジュールの関数（非公開を含む）の引数を、ソースの構文木から読み取った表を返す。
    .DESCRIPTION
        モジュールのソースが無ければ、空の表を返します。
        表は Get-SharedCommandTable と同じく、キーの大文字と小文字を区別しない ConcurrentDictionary です。
    .OUTPUTS
        [System.Collections.Concurrent.ConcurrentDictionary[string, object]]
    #>
    # PSScriptAnalyzer は return , の戻り値を Object[] とみなすが、呼び出し側には , で包んだ値がそのまま届く。
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '', Justification = 'return , で包んだ値は、そのまま 1 つの値として呼び出し側に届く')]
    [CmdletBinding()]
    [OutputType([System.Collections.Concurrent.ConcurrentDictionary[string, object]])]
    param()
    $moduleRoot = Join-Path -Path (Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent) -ChildPath 'TextDiff'
    $emptyTable = [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if (-not (Test-Path -LiteralPath $moduleRoot -PathType Container)) { return , $emptyTable }
    $files = @(Get-ChildItem -LiteralPath $moduleRoot -Recurse -File -Filter '*.ps1')
    # VS Code で編集している間に引数が変更されうるため、ソースの数か更新時刻が変化したら読み込み直す。
    $signature = '{0}:{1}' -f $files.Count, (@($files | ForEach-Object -Process { $_.LastWriteTimeUtc.Ticks } | Measure-Object -Maximum).Maximum)

    $cached = [System.AppDomain]::CurrentDomain.GetData($script:ModuleCacheKey)
    if ($null -ne $cached -and $cached.Signature -ceq $signature) { return , $cached.Table }

    # テストは InModuleScope の中で非公開の関数を呼び出し、それは Get-Command では取得できないため、ソースから読み取る。
    $table = $emptyTable
    foreach ($file in $files) {
        $fileAst = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$null)
        foreach ($definition in (Find-Node -Ast $fileAst -Type ([System.Management.Automation.Language.FunctionDefinitionAst]))) {
            $table[(Get-FunctionNameWithoutScope -Name $definition.Name)] = @(ConvertFrom-FunctionDefinition -Definition $definition)
        }
    }
    [System.AppDomain]::CurrentDomain.SetData($script:ModuleCacheKey, [PSCustomObject]@{ Signature = $signature; Table = $table })
    return , $table
}

function Get-CommandParameterList {
    <#
    .SYNOPSIS
        コマンド名から、その引数の一覧を返す。ネイティブコマンドは $null、見つからなければ空の一覧。
    .DESCRIPTION
        検査しているファイルの中で定義された関数、TextDiff モジュールの関数、Get-Command で取得できるコマンドの順に探します。
    .PARAMETER Name
        コマンド名。
    .PARAMETER LocalFunction
        検査しているファイルの中で定義された関数の引数の表（関数名 → 引数の一覧）。
    .PARAMETER ModuleFunction
        Get-ModuleFunctionTable が返す、モジュールの関数の引数の表。
    .OUTPUTS
        [PSCustomObject[]] ConvertFrom-FunctionDefinition と同じ形の一覧。
    #>
    # PSScriptAnalyzer は return , の戻り値を Object[] とみなすが、呼び出し側には , で包んだ値がそのまま届く。
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '', Justification = 'return , で包んだ値は、そのまま 1 つの値として呼び出し側に届く')]
    [CmdletBinding()]
    [OutputType([PSCustomObject[]])]
    param(
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [System.Collections.Generic.Dictionary[string, object]]$LocalFunction,
        [Parameter(Mandatory)] [System.Collections.Concurrent.ConcurrentDictionary[string, object]]$ModuleFunction
    )
    if ($LocalFunction.ContainsKey($Name)) { return , $LocalFunction[$Name] }
    if ($ModuleFunction.ContainsKey($Name)) { return , $ModuleFunction[$Name] }
    $commandTable = Get-SharedCommandTable
    if (-not $commandTable.ContainsKey($Name)) {
        $command = Get-Command -Name $Name -ErrorAction SilentlyContinue | Select-Object -First 1
        $commandTable[$Name] = if ($null -eq $command) { @() }
        elseif ($command -is [System.Management.Automation.ApplicationInfo]) { $null }
        else {
            @($command.Parameters.Values | ForEach-Object -Process {
                    [PSCustomObject]@{ Name = $_.Name; Aliases = @($_.Aliases); IsSwitch = $_.SwitchParameter }
                })
        }
    }
    return , $commandTable[$Name]
}

function Find-Parameter {
    <#
    .SYNOPSIS
        引数の一覧から、名前・別名・一意に決まる前方一致の省略形で引数を検索する。見つからなければ $null。
    .PARAMETER ParameterList
        Get-CommandParameterList が返す引数の一覧。
    .PARAMETER Name
        コマンドに書かれた引数名（- を除く）。
    .OUTPUTS
        [PSCustomObject]
    #>
    [CmdletBinding()]
    [OutputType([PSCustomObject])]
    param(
        [AllowNull()] [AllowEmptyCollection()] [object[]]$ParameterList,
        [Parameter(Mandatory)] [string]$Name
    )
    $exact = @($ParameterList | Where-Object -FilterScript { $_.Name -ieq $Name -or $_.Aliases -icontains $Name })
    if ($exact.Count -gt 0) { return $exact[0] }
    $prefixed = @($ParameterList | Where-Object -FilterScript { $_.Name.StartsWith($Name, [System.StringComparison]::OrdinalIgnoreCase) })
    if ($prefixed.Count -eq 1) { return $prefixed[0] }
    return $null
}

function Test-NonStringOperand {
    <#
    .SYNOPSIS
        式が文字列になりえない定数（数値、$null、$true、$false）かを返す。
    .PARAMETER Operand
        比較演算子の片側の式。
    .OUTPUTS
        [bool]
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Operand)
    if ($Operand -is [System.Management.Automation.Language.ConstantExpressionAst] -and
        $Operand -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { return $true }
    return ($Operand -is [System.Management.Automation.Language.VariableExpressionAst] -and
        @('null', 'true', 'false') -icontains $Operand.VariablePath.UserPath)
}

function Measure-AvoidLineContinuation {
    <#
    .SYNOPSIS
        バッククォート（`）による行の継続を検出する。
    .DESCRIPTION
        行末に空白が 1 つあるだけで継続が切れ、次の行が別の文になります。
        長い呼び出しは、スプラッティングか、演算子やパイプの位置での改行にします。
    .PARAMETER Token
        ファイルのトークン。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Token[]]$Token)

    foreach ($item in $Token) {
        if ($item.Kind -ceq [System.Management.Automation.Language.TokenKind]::LineContinuation) {
            ConvertTo-DiagnosticRecord -RuleName 'AvoidLineContinuation' -Extent $item.Extent -Message 'バッククォートで行を継続しない。スプラッティングか自然な改行にする'
        }
    }
}

function Measure-AvoidSingleLetterVariable {
    <#
    .SYNOPSIS
        1 文字の変数名を検出する（$_ などの自動変数を除く）。
    .DESCRIPTION
        呼び出したコマンドが、呼び出し元の同名の変数を上書きすることがあります（Invoke-Pester は $p を上書きする）。
        名前から役割も読み取れません。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    foreach ($variable in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.VariableExpressionAst]))) {
        $name = $variable.VariablePath.UserPath -ireplace '^(script|global|local|private|using):', ''
        if ($name.Length -eq 1 -and @('_', '?', '^', '$') -cnotcontains $name) {
            ConvertTo-DiagnosticRecord -RuleName 'AvoidSingleLetterVariable' -Extent $variable.Extent -Message "1 文字の変数名 `$$name を使わない。役割の分かる名前にする"
        }
    }
}

function Measure-AvoidBoolParameter {
    <#
    .SYNOPSIS
        [bool] の引数を検出する。
    .DESCRIPTION
        [bool] の引数は -Flag と書けず、-Flag:$true が必要です。[switch] を使います。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    foreach ($parameter in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.ParameterAst]))) {
        foreach ($attribute in $parameter.Attributes) {
            if ($attribute -is [System.Management.Automation.Language.TypeConstraintAst] -and
                @('bool', 'boolean', 'System.Boolean') -icontains $attribute.TypeName.FullName) {
                ConvertTo-DiagnosticRecord -RuleName 'AvoidBoolParameter' -Extent $parameter.Extent -Message "[bool] の引数 `$$($parameter.Name.VariablePath.UserPath) を作らない。[switch] にする"
            }
        }
    }
}

function Measure-AvoidPositionalArgument {
    <#
    .SYNOPSIS
        コマンドに位置指定で渡した引数を検出する。
    .DESCRIPTION
        位置指定で渡すと、引数の順序が変更されたときに、エラーにならずに別の引数に割り当てられます。
        Pester の構文（Describe / It / Should / Mock など）と、ネイティブコマンド（powershell.exe など）、
        & $変数 の呼び出しは対象外です。前者はテストの書き方の一部で、後者は PowerShell の
        引数ではないか、呼び出す対象を静的に特定できないためです。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    $moduleFunction = Get-ModuleFunctionTable
    $localFunction = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($definition in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.FunctionDefinitionAst]))) {
        $localFunction[(Get-FunctionNameWithoutScope -Name $definition.Name)] = @(ConvertFrom-FunctionDefinition -Definition $definition)
    }

    foreach ($commandAst in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.CommandAst]))) {
        $elements = $commandAst.CommandElements
        if ($elements[0] -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { continue }
        $commandName = $commandAst.GetCommandName()
        if ($script:PesterDsl -icontains $commandName) { continue }
        if ($commandName -imatch '\.exe$') { continue }
        $parameterList = Get-CommandParameterList -Name $commandName -LocalFunction $localFunction -ModuleFunction $moduleFunction
        if ($null -eq $parameterList) { continue }

        # -名前 の直後の要素は、その引数がスイッチでなければ値としてスキップする。
        for ($elementIndex = 1; $elementIndex -lt $elements.Count; $elementIndex++) {
            $element = $elements[$elementIndex]
            if ($element -is [System.Management.Automation.Language.CommandParameterAst]) {
                if ($null -ne $element.Argument) { continue }
                $parameter = Find-Parameter -ParameterList $parameterList -Name $element.ParameterName
                if ($null -ne $parameter -and $parameter.IsSwitch) { continue }
                $elementIndex++
                continue
            }
            if ($element -is [System.Management.Automation.Language.VariableExpressionAst] -and $element.Splatted) { continue }
            ConvertTo-DiagnosticRecord -RuleName 'AvoidPositionalArgument' -Extent $element.Extent -Message "$commandName に引数を位置で渡さない。-名前 を付ける"
        }
    }
}

function Measure-FormatOperatorInMethodArgument {
    <#
    .SYNOPSIS
        メソッドの引数にある、括弧で囲んでいない -f を検出する。
    .DESCRIPTION
        囲まないと "{0} {1}" -f $first, $second の , がメソッドの引数の区切りになり、書式の値が欠落します。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    foreach ($invocation in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.InvokeMemberExpressionAst]))) {
        foreach ($argument in @($invocation.Arguments)) {
            if ($argument -is [System.Management.Automation.Language.BinaryExpressionAst] -and
                $argument.Operator -ceq [System.Management.Automation.Language.TokenKind]::Format) {
                ConvertTo-DiagnosticRecord -RuleName 'FormatOperatorInMethodArgument' -Extent $argument.Extent -Message 'メソッドの引数の -f は括弧で囲む'
            }
        }
    }
}

function Measure-AvoidStartProcess {
    <#
    .SYNOPSIS
        Start-Process の呼び出しを検出する。
    .DESCRIPTION
        コンソールのプログラムを Start-Process で実行すると、-ArgumentList は要素を引用符で囲まずに空白で連結し、
        -Wait が無いと ExitCode が空になります。
        & と $LASTEXITCODE か、ProcessStartInfo を使います。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    foreach ($commandAst in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.CommandAst]))) {
        if ($commandAst.GetCommandName() -ieq 'Start-Process') {
            ConvertTo-DiagnosticRecord -RuleName 'AvoidStartProcess' -Extent $commandAst.Extent -Message 'Start-Process でコンソールのプログラムを動かさない。& と $LASTEXITCODE か ProcessStartInfo を使う'
        }
    }
}

function Measure-StandaloneScriptHeader {
    <#
    .SYNOPSIS
        単独で実行するスクリプトが、#Requires -Version 5.1 と、すべての引数を記載したヘルプを持つかを検査する。
    .DESCRIPTION
        ファイル直下に param() を持つものを、単独で実行するスクリプトとみなします。
        tests\ の下は対象外です（Pester が読み込むテストで、単独では実行しない）。
        #Requires とヘルプの間に空行が無いと、Get-Help がヘルプを認識しません。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    if ($null -eq $ScriptBlockAst.ParamBlock) { return }
    # Windows のパスは大文字と小文字を区別しない。
    $filePath = $ScriptBlockAst.Extent.File
    if ($filePath -and $filePath -imatch '[\\/]tests[\\/]') { return }

    $required = $ScriptBlockAst.ScriptRequirements
    if ($null -eq $required -or $required.RequiredPSVersion -cne [version]'5.1') {
        ConvertTo-DiagnosticRecord -RuleName 'StandaloneScriptHeader' -Extent $ScriptBlockAst.ParamBlock.Extent -Message '単独で実行するスクリプトは #Requires -Version 5.1 で始める'
    }
    $help = $ScriptBlockAst.GetHelpContent()
    if ($null -eq $help) {
        ConvertTo-DiagnosticRecord -RuleName 'StandaloneScriptHeader' -Extent $ScriptBlockAst.ParamBlock.Extent -Message 'ヘルプが認識されない。#Requires とヘルプの間に空行を挿入する'
        return
    }
    # ヘルプは引数名の大文字と小文字を保持しない。
    $documented = @($help.Parameters.Keys)
    foreach ($parameter in $ScriptBlockAst.ParamBlock.Parameters) {
        $name = $parameter.Name.VariablePath.UserPath
        if ($documented -inotcontains $name) {
            ConvertTo-DiagnosticRecord -RuleName 'StandaloneScriptHeader' -Extent $parameter.Extent -Message ".PARAMETER $name がヘルプに無い"
        }
    }
}

function Measure-ImplicitCaseComparison {
    <#
    .SYNOPSIS
        大文字と小文字の扱いを明示していない比較演算子を検出する。
    .DESCRIPTION
        PowerShell の比較演算子は、既定で大文字と小文字を区別しません。区別するものは -ceq のように c を、
        区別しないのが正しいもの（PowerShell 自身の名前、Windows のファイル名など）は -ieq のように i を付けます。
        -eq / -ne は、比較の相手が数値・$null・真偽値の定数なら対象外です。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    $stringOperators = @('like', 'notlike', 'match', 'notmatch', 'replace', 'split', 'contains', 'notcontains', 'in', 'notin')
    $equalityOperators = @('eq', 'ne')
    foreach ($node in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.BinaryExpressionAst]))) {
        $operatorName = $node.ErrorPosition.Text.TrimStart('-').ToLowerInvariant()
        # 数値・$null・真偽値の定数と比較する -eq / -ne には、大文字と小文字の区別が無いため、c と i の指定を要求しない。
        $comparesNonString = (Test-NonStringOperand -Operand $node.Left) -or (Test-NonStringOperand -Operand $node.Right)
        $isImplicitEquality = ($equalityOperators -ccontains $operatorName) -and -not $comparesNonString
        if (($stringOperators -ccontains $operatorName) -or $isImplicitEquality) {
            ConvertTo-DiagnosticRecord -RuleName 'ImplicitCaseComparison' -Extent $node.ErrorPosition -Message "$($node.ErrorPosition.Text) は大小文字の扱いを明示する（-c$operatorName か -i$operatorName）"
        }
    }
}

function Measure-InexactShouldOperator {
    <#
    .SYNOPSIS
        大文字と小文字を区別しない Should の比較を検出する。
    .DESCRIPTION
        -Be / -Match / -BeLike / -Contain / -BeIn と、-Throw のメッセージ照合は大文字と小文字を区別せず、
        大文字と小文字に関する不具合をテストで検出できません。-BeExactly / -MatchExactly / -BeLikeExactly を使います。
        -Contain / -BeIn は、-ccontains で比較した結果を Should -BeTrue で確認します。
        -Throw は、メッセージではなく -ExceptionType か -ErrorId で確認します。
        メッセージを照合しない -Throw と、-Not -Throw は対象外です。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    $replacement = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $replacement['Be'] = '-BeExactly'
    $replacement['Match'] = '-MatchExactly'
    $replacement['BeLike'] = '-BeLikeExactly'
    $replacement['Contain'] = '-ccontains の結果を -BeTrue'
    $replacement['BeIn'] = '-ccontains の結果を -BeTrue'
    foreach ($commandAst in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.CommandAst]))) {
        if ($commandAst.GetCommandName() -ine 'Should') { continue }
        $elements = @($commandAst.CommandElements)
        for ($elementIndex = 1; $elementIndex -lt $elements.Count; $elementIndex++) {
            $element = $elements[$elementIndex]
            if ($element -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
            $name = $element.ParameterName
            if ($replacement.ContainsKey($name)) {
                ConvertTo-DiagnosticRecord -RuleName 'InexactShouldOperator' -Extent $element.Extent -Message "Should -$name は大小文字を区別しない。$($replacement[$name]) で確かめる"
                continue
            }
            if ($name -ine 'Throw') { continue }
            $hasPositionalMessage = $elementIndex + 1 -lt $elements.Count -and
            $elements[$elementIndex + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]
            $hasNamedMessage = @($elements | Where-Object -FilterScript {
                    $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ieq 'ExpectedMessage' }).Count -gt 0
            if ($hasPositionalMessage -or $hasNamedMessage) {
                ConvertTo-DiagnosticRecord -RuleName 'InexactShouldOperator' -Extent $element.Extent -Message 'Should -Throw のメッセージ照合は大小文字を区別しない。-ExceptionType か -ErrorId で確かめる'
            }
        }
    }
}

function Get-LocalFunctionTable {
    <#
    .SYNOPSIS
        検査中のファイルで定義された関数の、引数の表を返す。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。
    .OUTPUTS
        [System.Collections.Generic.Dictionary[string, object]]
    #>
    [CmdletBinding()]
    # PSScriptAnalyzer は return , の戻り値を Object[] とみなすが、呼び出し側には , で包んだ値がそのまま届く。
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseOutputTypeCorrectly', '', Justification = 'return , で包んだ値は、そのまま 1 つの値として呼び出し側に届く')]
    [OutputType([System.Collections.Generic.Dictionary[string, object]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)
    $table = [System.Collections.Generic.Dictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($definition in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.FunctionDefinitionAst]))) {
        $table[(Get-FunctionNameWithoutScope -Name $definition.Name)] = @(ConvertFrom-FunctionDefinition -Definition $definition)
    }
    return , $table
}

function Get-CommandKind {
    <#
    .SYNOPSIS
        コマンドの呼び出しが、何を呼び出すかを返す。
    .DESCRIPTION
        名前が .exe などの拡張子で終わるものは Application、検査中のファイルか TextDiff モジュールで定義された関数は Function、
        それ以外は Get-Command の結果で決めます。& $変数 のように名前を静的に決められない呼び出しと、
        見つからないコマンド（別のファイルで定義された関数など）は空文字列を返します。
        Get-CommandParameterList は、見つからないコマンドもネイティブコマンドと同じ $null で返すため使いません。
    .PARAMETER CommandAst
        コマンドの呼び出しの節。
    .PARAMETER LocalFunction
        検査中のファイルで定義された関数の引数の表（Get-LocalFunctionTable の戻り値）。
    .PARAMETER ModuleFunction
        TextDiff モジュールの関数の引数の表（Get-ModuleFunctionTable の戻り値）。
    .OUTPUTS
        [string] Application / Cmdlet / Function / 空文字列。
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.CommandAst]$CommandAst,
        [Parameter(Mandatory)] [System.Collections.Generic.Dictionary[string, object]]$LocalFunction,
        [Parameter(Mandatory)] [System.Collections.Concurrent.ConcurrentDictionary[string, object]]$ModuleFunction
    )
    if ($CommandAst.CommandElements[0] -isnot [System.Management.Automation.Language.StringConstantExpressionAst]) { return '' }
    $commandName = $CommandAst.GetCommandName()
    if ($script:PesterDsl -icontains $commandName) { return 'Function' }
    # Windows の実行ファイルの拡張子は大小文字を区別しない。
    if ($commandName -imatch '\.(exe|cmd|bat|com)$') { return 'Application' }
    if ($LocalFunction.ContainsKey($commandName) -or $ModuleFunction.ContainsKey($commandName)) { return 'Function' }
    $kindTable = [System.AppDomain]::CurrentDomain.GetData($script:CommandKindCacheKey)
    if ($null -eq $kindTable) {
        $kindTable = [System.Collections.Concurrent.ConcurrentDictionary[string, string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        [System.AppDomain]::CurrentDomain.SetData($script:CommandKindCacheKey, $kindTable)
    }
    if (-not $kindTable.ContainsKey($commandName)) {
        $command = Get-Command -Name $commandName -ErrorAction SilentlyContinue | Select-Object -First 1
        $kindTable[$commandName] = if ($null -eq $command) { '' }
        elseif ($command -is [System.Management.Automation.AliasInfo]) { [string]$command.ResolvedCommand.CommandType }
        else { [string]$command.CommandType }
    }
    return $kindTable[$commandName]
}

function Test-NativeCommand {
    <#
    .SYNOPSIS
        コマンドの呼び出しが、ネイティブコマンドの呼び出しかを返す。
    .PARAMETER CommandAst
        コマンドの呼び出しの節。
    .PARAMETER LocalFunction
        検査中のファイルで定義された関数の引数の表（Get-LocalFunctionTable の戻り値）。
    .PARAMETER ModuleFunction
        TextDiff モジュールの関数の引数の表（Get-ModuleFunctionTable の戻り値）。
    .OUTPUTS
        [bool]
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.CommandAst]$CommandAst,
        [Parameter(Mandatory)] [System.Collections.Generic.Dictionary[string, object]]$LocalFunction,
        [Parameter(Mandatory)] [System.Collections.Concurrent.ConcurrentDictionary[string, object]]$ModuleFunction
    )
    return (Get-CommandKind -CommandAst $CommandAst -LocalFunction $LocalFunction -ModuleFunction $ModuleFunction) -ceq 'Application'
}

function Get-BlockStatement {
    <#
    .SYNOPSIS
        節を含む文のうち、文の並び（ブロック）の直下にある文を返す。
    .PARAMETER Ast
        調べる節。
    .OUTPUTS
        [System.Management.Automation.Language.Ast] 見つからなければ $null。
    #>
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.Ast])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Ast)
    $node = $Ast
    while ($null -ne $node.Parent) {
        $parent = $node.Parent
        if ($parent -is [System.Management.Automation.Language.NamedBlockAst]) { return $node }
        # @() と $() の中の文の並びは式の一部なので、その外側の文を探す。
        $inExpression = $parent.Parent -is [System.Management.Automation.Language.ArrayExpressionAst] -or
        $parent.Parent -is [System.Management.Automation.Language.SubExpressionAst]
        if ($parent -is [System.Management.Automation.Language.StatementBlockAst] -and -not $inExpression) { return $node }
        $node = $parent
    }
    return $null
}

function Test-ExitCodeReference {
    <#
    .SYNOPSIS
        節の中で、指定した位置より後ろに $LASTEXITCODE を参照しているかを返す。
    .PARAMETER Ast
        探す範囲の節。
    .PARAMETER AfterOffset
        この位置より後ろの参照だけを数える。
    .OUTPUTS
        [bool]
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Ast,
        [int]$AfterOffset = -1
    )
    foreach ($variable in (Find-Node -Ast $Ast -Type ([System.Management.Automation.Language.VariableExpressionAst]))) {
        # $global:LASTEXITCODE も同じ変数。変数名は大小文字を区別しない。
        if ($variable.Extent.StartOffset -gt $AfterOffset -and $variable.VariablePath.UserPath -imatch '(^|:)LASTEXITCODE$') { return $true }
    }
    return $false
}

function Get-VariableOwner {
    <#
    .SYNOPSIS
        変数が属する範囲（その変数を含む関数、関数の外ならファイル全体）の節を返す。
    .PARAMETER Variable
        変数の節。
    .OUTPUTS
        [System.Management.Automation.Language.Ast]
    #>
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.Ast])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.VariableExpressionAst]$Variable)
    $node = $Variable.Parent
    $root = $Variable
    # $script: と $global: は、関数をまたいで同じ変数を指す。
    $crossesScope = $Variable.VariablePath.IsScript -or $Variable.VariablePath.IsGlobal
    while ($null -ne $node) {
        # param() を持つスクリプトブロックは、関数と同じく呼び出されて別のスコープで動く。
        $isCallable = $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -or
        ($node -is [System.Management.Automation.Language.ScriptBlockAst] -and $null -ne $node.ParamBlock -and $null -ne $node.Parent)
        if ($isCallable -and -not $crossesScope) { return $node }
        $root = $node
        $node = $node.Parent
    }
    return $root
}

function Get-InvokingStatement {
    <#
    .SYNOPSIS
        文の並びが、その場で呼ぶスクリプトブロック（& { } / . { }）の本体なら、それを呼ぶ文を返す。
    .PARAMETER Block
        文の並びの節。
    .OUTPUTS
        [System.Management.Automation.Language.Ast] その場で呼ぶスクリプトブロックの本体でなければ $null。
    #>
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.Ast])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Block)
    $scriptBlock = $Block.Parent
    if ($scriptBlock -isnot [System.Management.Automation.Language.ScriptBlockAst]) { return $null }
    $expression = $scriptBlock.Parent
    if ($expression -isnot [System.Management.Automation.Language.ScriptBlockExpressionAst]) { return $null }
    $invocation = $expression.Parent
    $invokers = @([System.Management.Automation.Language.TokenKind]::Ampersand, [System.Management.Automation.Language.TokenKind]::Dot)
    if ($invocation -isnot [System.Management.Automation.Language.CommandAst] -or
        $invokers -cnotcontains $invocation.InvocationOperator -or
        -not [object]::ReferenceEquals($invocation.CommandElements[0], $expression)) { return $null }
    return Get-BlockStatement -Ast $invocation
}

function Measure-NativeExitCodeCheck {
    <#
    .SYNOPSIS
        ネイティブコマンドの直後で $LASTEXITCODE を確かめているかを調べる。
    .DESCRIPTION
        ネイティブコマンドは失敗しても例外を出さず、$LASTEXITCODE に終了コードを残すだけです。
        呼び出しを含む文か、その次の文で $LASTEXITCODE を参照していなければ指摘します。
        呼び出しが、その場で呼ぶスクリプトブロック（& { } / . { }）の最後の文なら、その外側の文と次の文も見ます。
        想定どおりの 0 以外の終了コード（robocopy の 1～7 など）を処理したら、$LASTEXITCODE を 0 に戻します。
        exit $LASTEXITCODE で終わるラッパー（CI の shell: powershell など）が、残った終了コードを失敗とみなすためです。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    $moduleFunction = Get-ModuleFunctionTable
    $localFunction = Get-LocalFunctionTable -ScriptBlockAst $ScriptBlockAst
    foreach ($commandAst in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.CommandAst]))) {
        if (-not (Test-NativeCommand -CommandAst $commandAst -LocalFunction $localFunction -ModuleFunction $moduleFunction)) { continue }
        $checked = $false
        $statement = Get-BlockStatement -Ast $commandAst
        while ($null -ne $statement) {
            if (Test-ExitCodeReference -Ast $statement -AfterOffset $commandAst.Extent.StartOffset) {
                $checked = $true
                break
            }
            $statements = @($statement.Parent.Statements)
            $index = [array]::IndexOf($statements, $statement)
            if ($index + 1 -lt $statements.Count) {
                $checked = Test-ExitCodeReference -Ast $statements[$index + 1]
                break
            }
            $statement = Get-InvokingStatement -Block $statement.Parent
        }
        if ($checked) { continue }
        ConvertTo-DiagnosticRecord -RuleName 'NativeExitCodeCheck' -Extent $commandAst.Extent -Message "$($commandAst.GetCommandName()) の直後で `$LASTEXITCODE を確かめる。想定どおりの 0 以外の終了コードを処理したら 0 に戻す"
    }
}

function Measure-CountOnScalar {
    <#
    .SYNOPSIS
        @() で囲まずに受け取ったコマンドの結果に、.Count を使っていないかを調べる。
    .DESCRIPTION
        コマンドは結果が 1 つならその値を、0 なら $null を返します。Windows PowerShell 5.1 の Set-StrictMode では、
        配列でない値の .Count は例外になります。コマンドの呼び出しは @() で囲んでから .Count を使います。
        (コマンド).Count と、直前の代入でコマンドの結果を @() で囲まずに受け取った変数の .Count を指摘します。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    $moduleFunction = Get-ModuleFunctionTable
    $localFunction = Get-LocalFunctionTable -ScriptBlockAst $ScriptBlockAst
    # 関数は , $list で配列のまま返せるため、結果の形は静的に分からない。要素を 1 つずつ出力するコマンドレットだけを対象にする。
    # New-Object は作ったオブジェクトを 1 つ返す。
    $isCommandPipeline = {
        param($Statement)
        if ($Statement -isnot [System.Management.Automation.Language.PipelineAst]) { return $false }
        $last = $Statement.PipelineElements[-1]
        if ($last -isnot [System.Management.Automation.Language.CommandAst] -or $last.GetCommandName() -ieq 'New-Object') { return $false }
        return (Get-CommandKind -CommandAst $last -LocalFunction $localFunction -ModuleFunction $moduleFunction) -ceq 'Cmdlet'
    }
    $assignments = @(Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.AssignmentStatementAst]) | Where-Object -FilterScript {
            $_.Left -is [System.Management.Automation.Language.VariableExpressionAst] })
    foreach ($node in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.MemberExpressionAst]))) {
        if ($node -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -or $node.Static) { continue }
        if ($node.Member -isnot [System.Management.Automation.Language.StringConstantExpressionAst] -or $node.Member.Value -ine 'Count') { continue }
        $target = $node.Expression
        $isScalarResult = $false
        if ($target -is [System.Management.Automation.Language.ParenExpressionAst]) {
            $isScalarResult = & $isCommandPipeline $target.Pipeline
        }
        elseif ($target -is [System.Management.Automation.Language.VariableExpressionAst]) {
            $owner = Get-VariableOwner -Variable $target
            # 変数名は大小文字を区別しない。
            $previous = @($assignments | Where-Object -FilterScript {
                    $_.Left.VariablePath.UserPath -ieq $target.VariablePath.UserPath -and
                    $_.Extent.EndOffset -le $node.Extent.StartOffset -and
                    [object]::ReferenceEquals((Get-VariableOwner -Variable $_.Left), $owner)
                })
            if ($previous.Count -gt 0) { $isScalarResult = & $isCommandPipeline $previous[-1].Right }
        }
        if ($isScalarResult) {
            ConvertTo-DiagnosticRecord -RuleName 'CountOnScalar' -Extent $node.Extent -Message 'コマンドの結果は 1 つならその値、0 なら $null になり、StrictMode では .Count が例外になる。@() で囲んで受け取る'
        }
    }
}

function Measure-VariableNameCase {
    <#
    .SYNOPSIS
        同じ範囲の中で、大小文字だけが違う綴りの変数を使っていないかを調べる。
    .DESCRIPTION
        変数名は大小文字を区別しないため、$Result と $result は同じ変数です。別の変数のつもりで書くと値が混ざります。
        範囲は、変数を含む関数（関数の外ならファイル全体）です。$script: と $global: はファイル全体を範囲にします。
        $env: などのドライブの変数と、$null / $true / $false は対象外です。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    # キーは「範囲の開始位置:小文字の変数名」、値は最初に現れた綴り。
    $firstSpelling = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
    foreach ($variable in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.VariableExpressionAst]))) {
        $path = $variable.VariablePath
        if ($path.IsDriveQualified) { continue }
        $name = $path.UserPath
        if (@('null', 'true', 'false') -icontains $name) { continue }
        $owner = Get-VariableOwner -Variable $variable
        $key = '{0}:{1}' -f $owner.Extent.StartOffset, $name.ToLowerInvariant()
        if (-not $firstSpelling.ContainsKey($key)) {
            $firstSpelling[$key] = $name
            continue
        }
        if ($firstSpelling[$key] -cne $name) {
            ConvertTo-DiagnosticRecord -RuleName 'VariableNameCase' -Extent $variable.Extent -Message "`$$name は `$$($firstSpelling[$key]) と大小文字だけが違い、同じ変数になる。綴りを揃えるか、別の名前にする"
        }
    }
}

function Measure-SuppressionJustification {
    <#
    .SYNOPSIS
        理由（Justification）の無い SuppressMessageAttribute を調べる。
    .DESCRIPTION
        理由の無い抑止は、誤検知なのか直すのを避けたのかが後から分かりません。Justification に理由を書きます。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    foreach ($attribute in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.AttributeAst]))) {
        # 型名は大小文字を区別しない。
        if ($attribute.TypeName.FullName -inotmatch '^(System\.)?(Diagnostics\.CodeAnalysis\.)?SuppressMessage(Attribute)?$') { continue }
        $justification = @($attribute.NamedArguments | Where-Object -FilterScript { $_.ArgumentName -ieq 'Justification' })
        $hasReason = $justification.Count -gt 0 -and
        $justification[0].Argument -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
        -not [string]::IsNullOrWhiteSpace($justification[0].Argument.Value)
        if (-not $hasReason) {
            ConvertTo-DiagnosticRecord -RuleName 'SuppressionJustification' -Extent $attribute.Extent -Message 'SuppressMessageAttribute には Justification で抑止の理由を書く'
        }
    }
}

Export-ModuleMember -Function Measure-*
