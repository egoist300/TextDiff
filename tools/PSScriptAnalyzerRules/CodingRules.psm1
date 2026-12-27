#Requires -Version 5.1

Set-StrictMode -Version 3.0

# Pester の構文。名前付きの引数にすると読みにくくなるため、位置指定を許可する。
$script:PesterDsl = @('Describe', 'Context', 'It', 'BeforeAll', 'AfterAll', 'BeforeEach', 'AfterEach', 'BeforeDiscovery', 'Should', 'Mock', 'InModuleScope')

# PSScriptAnalyzer はファイルごとにこのモジュールを読み込み直すため、引数の表はモジュールの変数ではなく AppDomain に置く。
$script:SharedCacheKey = 'TextDiff.CodingRules.CommandParameterCache'
$script:ModuleCacheKey = 'TextDiff.CodingRules.ModuleFunctionCache'
$script:CommandKindCacheKey = 'TextDiff.CodingRules.CommandKindCache'

function New-Finding {
    <#
    .SYNOPSIS
        指摘を 1 件作る。
    .DESCRIPTION
        重大度はすべて Warning にします。
    .PARAMETER RuleName
        ルールの名前。
    .PARAMETER Message
        指摘の文言。
    .PARAMETER Extent
        指摘する位置。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord]
    #>
    # PSScriptAnalyzer は New の動詞だけで状態を変える関数とみなすが、値を組み立てて返すだけで状態を変えない。
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = '値を組み立てて返すだけで状態を変えない')]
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
        探す範囲の構文木。入れ子のスクリプトブロックの中も探します。
    .PARAMETER Type
        探す節の型。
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
        PSScriptAnalyzer がルールに渡したスクリプトブロック。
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
        関数の定義から、引数の一覧を取り出す。
    .PARAMETER Definition
        関数の定義の節。param() で書いた引数と、関数名の後ろの括弧で書いた引数の両方を読みます。
    .OUTPUTS
        [PSCustomObject[]] 引数ごとに Name（引数名）/ Aliases（別名の配列）/ IsSwitch（[switch] か）を持つ。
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
        関数名から、script: などのスコープの指定を外す。
    .PARAMETER Name
        関数名。
    .OUTPUTS
        [string]
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([Parameter(Mandatory)] [string]$Name)
    return ($Name -ireplace '^(script|global|local):', '')
}

function New-ParameterTable {
    <#
    .SYNOPSIS
        コマンド名をキーに引数の一覧を持つ、空の表を作る。
    .DESCRIPTION
        コマンド名は大小文字を区別しないため、キーの大小文字を区別しない表を返します。
        並行して実行されるルールの呼び出しから共有されるため、ConcurrentDictionary で返します。
    .OUTPUTS
        [System.Collections.Concurrent.ConcurrentDictionary[string, object]]
    #>
    # PSScriptAnalyzer は New の動詞だけで状態を変える関数とみなすが、値を組み立てて返すだけで状態を変えない。
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = '値を組み立てて返すだけで状態を変えない')]
    [CmdletBinding()]
    [OutputType([System.Collections.Concurrent.ConcurrentDictionary[string, object]])]
    param()
    return , [System.Collections.Concurrent.ConcurrentDictionary[string, object]]::new([System.StringComparer]::OrdinalIgnoreCase)
}

function Get-SharedCommandTable {
    <#
    .SYNOPSIS
        Get-Command で取得したコマンドの引数の表を返す。
    .DESCRIPTION
        表はプロセスの中で 1 つだけ作り、AppDomain に置いて共有します。
        Get-Command で取得したコマンドの引数は、プロセスが続く限り変化しないためです。
    .OUTPUTS
        [System.Collections.Concurrent.ConcurrentDictionary[string, object]]
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Concurrent.ConcurrentDictionary[string, object]])]
    param()
    $table = [System.AppDomain]::CurrentDomain.GetData($script:SharedCacheKey)
    if ($null -eq $table) {
        $table = New-ParameterTable
        [System.AppDomain]::CurrentDomain.SetData($script:SharedCacheKey, $table)
    }
    return , $table
}

function Get-ModuleFunctionTable {
    <#
    .SYNOPSIS
        TextDiff モジュールの関数（非公開を含む）の引数の表を返す。
    .DESCRIPTION
        モジュールのソースが無ければ、空の表を返します。
    .OUTPUTS
        [System.Collections.Concurrent.ConcurrentDictionary[string, object]]
    #>
    [CmdletBinding()]
    [OutputType([System.Collections.Concurrent.ConcurrentDictionary[string, object]])]
    param()
    $moduleRoot = Join-Path -Path (Split-Path -Path (Split-Path -Path $PSScriptRoot -Parent) -Parent) -ChildPath 'TextDiff'
    if (-not (Test-Path -LiteralPath $moduleRoot -PathType Container)) { return , (New-ParameterTable) }
    $files = @(Get-ChildItem -LiteralPath $moduleRoot -Recurse -File -Filter '*.ps1')

    # VS Code で編集している間に引数が変更されうるため、ソースの数か更新時刻が変化したら読み込み直す。
    $signature = '{0}:{1}' -f $files.Count, (@($files | ForEach-Object -Process { $_.LastWriteTimeUtc.Ticks } | Measure-Object -Maximum).Maximum)
    $cached = [System.AppDomain]::CurrentDomain.GetData($script:ModuleCacheKey)
    if ($null -ne $cached -and $cached.Signature -ceq $signature) { return , $cached.Table }

    # テストは InModuleScope の中で非公開の関数を呼び出し、それは Get-Command では取得できないため、ソースから読み取る。
    $table = New-ParameterTable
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
        コマンドの引数の一覧を返す。
    .DESCRIPTION
        検査中のファイルで定義された関数、TextDiff モジュールの関数、Get-Command で取得できるコマンドの順に探します。
    .PARAMETER Name
        コマンド名。
    .PARAMETER LocalFunction
        検査中のファイルで定義された関数の引数の表。
    .PARAMETER ModuleFunction
        TextDiff モジュールの関数の引数の表（Get-ModuleFunctionTable の戻り値）。
    .OUTPUTS
        [PSCustomObject[]] ConvertFrom-FunctionDefinition と同じ形の一覧。ネイティブコマンドなら $null、見つからなければ空の一覧。
    #>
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
        引数の一覧から、呼び出しで書かれた引数名に当たる引数を探す。
    .DESCRIPTION
        名前か別名が一致する引数を返します。無ければ、前方一致の省略形（-Arg など）が 1 つに決まるときだけ、その引数を返します。
    .PARAMETER ParameterList
        引数の一覧（Get-CommandParameterList の戻り値）。$null や空でもかまいません。
    .PARAMETER Name
        呼び出しで書かれた引数名（- を除く）。
    .OUTPUTS
        [PSCustomObject] 見つかった引数。無ければ $null。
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
        式が、文字列になりえない定数（数値・$null・$true・$false）かを返す。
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
        バッククォート（`）で行を継続していないかを調べる。
    .DESCRIPTION
        行末に空白が 1 つ入るだけで継続が切れ、次の行が別の文になります。
        長い呼び出しはスプラッティングか、演算子やパイプでの自然な改行にします。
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
            New-Finding -RuleName 'AvoidLineContinuation' -Extent $item.Extent -Message 'バッククォートで行を継続しない。スプラッティングか自然な改行にする'
        }
    }
}

function Measure-AvoidSingleLetterVariable {
    <#
    .SYNOPSIS
        1 文字の変数名を使っていないかを調べる（$_ などの自動変数を除く）。
    .DESCRIPTION
        呼んだコマンドが、呼び出し元の同名の変数を上書きしえます（Invoke-Pester は $p を上書きする）。
        名前から役割も読めません。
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
            New-Finding -RuleName 'AvoidSingleLetterVariable' -Extent $variable.Extent -Message "1 文字の変数名 `$$name を使わない。役割の分かる名前にする"
        }
    }
}

function Measure-AvoidBoolParameter {
    <#
    .SYNOPSIS
        [bool] の引数を作っていないかを調べる。
    .DESCRIPTION
        [bool] の引数は -Flag と書けず、-Flag:$true が要ります。[switch] を使います。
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
                New-Finding -RuleName 'AvoidBoolParameter' -Extent $parameter.Extent -Message "[bool] の引数 `$$($parameter.Name.VariablePath.UserPath) を作らない。[switch] にする"
            }
        }
    }
}

function Measure-AvoidPositionalArgument {
    <#
    .SYNOPSIS
        コマンドに引数を位置で渡していないかを調べる。
    .DESCRIPTION
        位置で渡すと、引数の並びが変わったときに黙って別の引数に入ります。
        Pester の構文（Describe / It / Should / Mock など）と、ネイティブコマンド（robocopy.exe など）、
        & $変数 の呼び出しは対象外です。ネイティブコマンドの引数は PowerShell の引数ではなく、
        & $変数 は何が呼ばれるかを静的に決められないためです。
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
            New-Finding -RuleName 'AvoidPositionalArgument' -Extent $element.Extent -Message "$commandName に引数を位置で渡さない。-名前 を付ける"
        }
    }
}

function Measure-FormatOperatorInMethodArgument {
    <#
    .SYNOPSIS
        メソッドの引数に、括弧で囲まない -f を書いていないかを調べる。
    .DESCRIPTION
        囲まないと "{0} {1}" -f $a, $b の , がメソッドの引数の区切りになり、書式の値が欠けます。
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
                New-Finding -RuleName 'FormatOperatorInMethodArgument' -Extent $argument.Extent -Message 'メソッドの引数の -f は括弧で囲む'
            }
        }
    }
}

function Measure-AvoidStartProcess {
    <#
    .SYNOPSIS
        Start-Process でコンソールのプログラムを動かしていないかを調べる。
    .DESCRIPTION
        -ArgumentList は要素を引用せずに空白でつなぎ、-Wait が無いと ExitCode が空になります。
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
            New-Finding -RuleName 'AvoidStartProcess' -Extent $commandAst.Extent -Message 'Start-Process でコンソールのプログラムを動かさない。& と $LASTEXITCODE か ProcessStartInfo を使う'
        }
    }
}

function Measure-ScriptVersionHeader {
    <#
    .SYNOPSIS
        スクリプト（.ps1 と .psm1）が、#Requires -Version 5.1 と空行で始まるかを調べる。
    .DESCRIPTION
        ファイルのパスが分からないとき（-ScriptDefinition で渡されたとき）は検査しません。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    # .psd1 もルールに渡されるが、データファイルなので #Requires を書かない。Windows のパスは大小文字を区別しない。
    if ($ScriptBlockAst.Extent.File -inotmatch '\.psm?1$') { return }

    # ScriptRequirements では、#Requires の位置と、次の行が空行かどうかが分からないため、本文を調べる。
    # 空行が要るのは、直後にヘルプを書くスクリプトで、Get-Help がヘルプを認識するため。
    $text = $ScriptBlockAst.Extent.StartScriptPosition.GetFullScript()
    if ($text -cnotmatch '\A#Requires -Version 5\.1\r?\n\r?\n') {
        New-Finding -RuleName 'ScriptVersionHeader' -Extent $ScriptBlockAst.Extent -Message '.ps1 と .psm1 は、1 行目を #Requires -Version 5.1、2 行目を空行にする'
    }
}

function Measure-StandaloneScriptHeader {
    <#
    .SYNOPSIS
        単独で実行するスクリプトが、すべての引数を書いたヘルプを持つかを調べる。
    .DESCRIPTION
        ファイル直下に param() を持つものを、単独で実行するスクリプトとみなします。
        tests\ の下は対象外です（dot-source される補助で、単独では実行しない）。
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
    # Windows のパスは大小文字を区別しない。
    $filePath = $ScriptBlockAst.Extent.File
    if ($filePath -and $filePath -imatch '[\\/]tests[\\/]') { return }

    $help = $ScriptBlockAst.GetHelpContent()
    if ($null -eq $help) {
        New-Finding -RuleName 'StandaloneScriptHeader' -Extent $ScriptBlockAst.ParamBlock.Extent -Message 'ヘルプが認識されない。#Requires とヘルプの間に空行を入れる'
        return
    }
    # ヘルプは引数名の大小文字を保持しない。
    $documented = @($help.Parameters.Keys)
    foreach ($parameter in $ScriptBlockAst.ParamBlock.Parameters) {
        $name = $parameter.Name.VariablePath.UserPath
        if ($documented -inotcontains $name) {
            New-Finding -RuleName 'StandaloneScriptHeader' -Extent $parameter.Extent -Message ".PARAMETER $name がヘルプに無い"
        }
    }
}

function Measure-ImplicitCaseComparison {
    <#
    .SYNOPSIS
        大小文字の扱いを明示していない比較演算子を調べる。
    .DESCRIPTION
        PowerShell の比較演算子は既定で大小文字を区別しません。識別子は -ceq のように c を、
        区別しないのが正しいもの（ホスト名、Windows のファイル名など）は -ieq のように i を付けます。
        -eq / -ne は数値や $null にも使うため、相手が数値・$null・真偽値の定数なら求めません。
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
        $comparesNonString = (Test-NonStringOperand -Operand $node.Left) -or (Test-NonStringOperand -Operand $node.Right)
        $isImplicitEquality = ($equalityOperators -ccontains $operatorName) -and -not $comparesNonString
        if (($stringOperators -ccontains $operatorName) -or $isImplicitEquality) {
            New-Finding -RuleName 'ImplicitCaseComparison' -Extent $node.ErrorPosition -Message "$($node.ErrorPosition.Text) は大小文字の扱いを明示する（-c$operatorName か -i$operatorName）"
        }
    }
}

function Measure-SwitchWithoutCaseSensitive {
    <#
    .SYNOPSIS
        -CaseSensitive の無い switch を調べる。
    .DESCRIPTION
        switch は既定で大小文字を区別しません。区別しない判定が要るときは、
        値を先に正規化（ToLowerInvariant など）してから -CaseSensitive で比べます。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    foreach ($node in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.SwitchStatementAst]))) {
        if (($node.Flags -band [System.Management.Automation.Language.SwitchFlags]::CaseSensitive) -eq 0) {
            New-Finding -RuleName 'SwitchWithoutCaseSensitive' -Extent $node.Extent -Message 'switch には -CaseSensitive を付ける'
        }
    }
}

function Measure-ValidateSetIgnoreCase {
    <#
    .SYNOPSIS
        IgnoreCase = $false の無い ValidateSet を調べる。
    .DESCRIPTION
        ValidateSet は既定で大小文字を区別せずに受け付けます。受け付けた値を -ceq で比べると、
        'exists' を通したのに 'Exists' と一致しない、が起きます。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    foreach ($node in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.AttributeAst]))) {
        if ($node.TypeName.Name -ine 'ValidateSet') { continue }
        $ignoreCase = @($node.NamedArguments | Where-Object -FilterScript { $_.ArgumentName -ieq 'IgnoreCase' -and $_.Argument.Extent.Text -ieq '$false' })
        if ($ignoreCase.Count -eq 0) {
            New-Finding -RuleName 'ValidateSetIgnoreCase' -Extent $node.Extent -Message 'ValidateSet には IgnoreCase = $false を付ける'
        }
    }
}

function Measure-CommandWithoutCaseSensitive {
    <#
    .SYNOPSIS
        -CaseSensitive の無い Sort-Object / Group-Object / Select-String / Compare-Object を調べる。
    .DESCRIPTION
        どれも既定で大小文字を区別しません。Sort-Object -Unique では、大小文字だけ違う値が 1 つにまとまります。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    $caseSensitiveCommands = @('Sort-Object', 'Group-Object', 'Select-String', 'Compare-Object')
    foreach ($node in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.CommandAst]))) {
        $commandName = $node.GetCommandName()
        if ($null -eq $commandName -or $caseSensitiveCommands -inotcontains $commandName) { continue }
        $hasSwitch = @($node.CommandElements | Where-Object -FilterScript {
                $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ieq 'CaseSensitive' }).Count -gt 0
        if (-not $hasSwitch) {
            New-Finding -RuleName 'CommandWithoutCaseSensitive' -Extent $node.Extent -Message "$commandName には -CaseSensitive を付ける"
        }
    }
}

function Measure-FileEncodingParameter {
    <#
    .SYNOPSIS
        -Encoding の無い Get-Content / Set-Content / Add-Content / Out-File / Import-Csv / Export-Csv を調べる。
    .DESCRIPTION
        スプラッティングを使う呼び出しは、-Encoding を渡しているかを構文から判定できないため、対象外です。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    $encodingCommands = @('Get-Content', 'Set-Content', 'Add-Content', 'Out-File', 'Import-Csv', 'Export-Csv')
    foreach ($node in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.CommandAst]))) {
        $commandName = $node.GetCommandName()
        if ($null -eq $commandName -or $encodingCommands -inotcontains $commandName) { continue }
        $isSpecified = @($node.CommandElements | Where-Object -FilterScript {
                ($_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ieq 'Encoding') -or
                ($_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted) }).Count -gt 0
        if (-not $isSpecified) {
            New-Finding -RuleName 'FileEncodingParameter' -Extent $node.Extent -Message "$commandName には -Encoding を付ける"
        }
    }
}

function Measure-StringComparisonMethod {
    <#
    .SYNOPSIS
        比較の規則を明示していない文字列のメソッドを調べる。
    .DESCRIPTION
        - StartsWith / EndsWith は、既定でカルチャに依存して比べます。StringComparison を渡します。
        - 引数 1 つの .IndexOf() / .LastIndexOf() は、文字列ならカルチャ依存、リストなら別物で、
          どちらかを書き方から見分けられません。文字列は StringComparison を渡し、
          リストは [array]::IndexOf(@($list), $item) と書きます。
        - ToLower() / ToUpper() は、実行する環境のカルチャで結果が変わります（トルコ語の i など）。
          ToLowerInvariant() / ToUpperInvariant() を使います。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    foreach ($node in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.InvokeMemberExpressionAst]))) {
        if ($node.Static) { continue }
        $member = $node.Member.Extent.Text
        # 引数の無い呼び出しでは Arguments が $null になる。@() で包むと $null を 1 つ持つ配列になるので分ける
        $arguments = @()
        if ($null -ne $node.Arguments) { $arguments = @($node.Arguments) }
        $hasComparison = @($arguments | Where-Object -FilterScript { $_.Extent.Text -imatch 'StringComparison' }).Count -gt 0
        if (@('StartsWith', 'EndsWith') -icontains $member -and -not $hasComparison) {
            New-Finding -RuleName 'StringComparisonMethod' -Extent $node.Extent -Message ".$member() には [System.StringComparison] を渡す"
        }
        elseif (@('IndexOf', 'LastIndexOf') -icontains $member -and $arguments.Count -eq 1) {
            New-Finding -RuleName 'StringComparisonMethod' -Extent $node.Extent -Message ".$member() は、文字列なら [System.StringComparison] を渡し、リストなら [array]::$member(@(リスト), 値) と書く"
        }
        elseif (@('ToLower', 'ToUpper') -icontains $member -and $arguments.Count -eq 0) {
            New-Finding -RuleName 'StringComparisonMethod' -Extent $node.Extent -Message ".$member() ではなく .$($member)Invariant() を使う"
        }
    }
}

function Measure-PSObjectPropertyIndexer {
    <#
    .SYNOPSIS
        PSObject.Properties['名前'] で JSON のキーを読んでいないかを調べる。
    .DESCRIPTION
        PSObject.Properties の添字は大小文字を区別しないため、"Hosts" が hosts として読まれます。
        モジュールの中では Find-JsonProperty を、外では名前を -ceq で比べて探します。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    foreach ($node in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.IndexExpressionAst]))) {
        if ($node.Target -is [System.Management.Automation.Language.MemberExpressionAst] -and
            $node.Target.Member.Extent.Text -ieq 'Properties' -and $node.Target.Expression.Extent.Text -imatch '\.PSObject$') {
            New-Finding -RuleName 'PSObjectPropertyIndexer' -Extent $node.Extent -Message 'PSObject.Properties[''名前''] は大小文字を区別しない。Find-JsonProperty を使う'
        }
    }
}

function Measure-IdentifierTableLiteral {
    <#
    .SYNOPSIS
        @{} / [ordered]@{} で作った表に、変数のキーで書き込んでいないかを調べる。
    .DESCRIPTION
        @{} と [ordered]@{} はキーの大小文字を区別しません。スプラッティングはキーを固定の文字列で書き、
        名前を引く表はあとから変数のキーで書き込むので、書き込み方で見分けられます。
        変数のキーで書き込む表は、モジュールの中では New-CaseSensitiveHashtable、
        外では大小文字の扱いを明示した Dictionary で作ります。
        ただし @変数 としてスプラッティングに使う表は対象外です。キーは引数名で、
        PowerShell 自身が大小文字を区別しない名前だからです。
        同じファイルの中で @{} を代入した変数だけを追うので、引数で受け取った表は見ません。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }
    # 変数名は大小文字を区別しない
    $literalTables = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $assignments = @(Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.AssignmentStatementAst]))
    foreach ($assignment in $assignments) {
        $right = $assignment.Right
        if ($right -is [System.Management.Automation.Language.PipelineAst] -and $right.PipelineElements.Count -eq 1) { $right = $right.PipelineElements[0] }
        if ($right -is [System.Management.Automation.Language.CommandExpressionAst]) { $right = $right.Expression }
        # [ordered]@{} は、型の変換の中にハッシュテーブルのリテラルがある形
        $isOrdered = $right -is [System.Management.Automation.Language.ConvertExpressionAst] -and
        $right.Type.TypeName.Name -ieq 'ordered' -and $right.Child -is [System.Management.Automation.Language.HashtableAst]
        if ($assignment.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
            ($right -is [System.Management.Automation.Language.HashtableAst] -or $isOrdered)) {
            [void]$literalTables.Add($assignment.Left.VariablePath.UserPath)
        }
    }
    # スプラッティングに使う表は、キーが引数名なので @{} のままが正しい
    $splatted = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($variable in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.VariableExpressionAst]))) {
        if ($variable.Splatted) { [void]$splatted.Add($variable.VariablePath.UserPath) }
    }
    foreach ($assignment in $assignments) {
        $left = $assignment.Left
        if ($left -isnot [System.Management.Automation.Language.IndexExpressionAst]) { continue }
        if ($left.Target -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
        if (-not $literalTables.Contains($left.Target.VariablePath.UserPath)) { continue }
        if ($splatted.Contains($left.Target.VariablePath.UserPath)) { continue }
        if ($left.Index -is [System.Management.Automation.Language.StringConstantExpressionAst]) { continue }
        New-Finding -RuleName 'IdentifierTableLiteral' -Extent $left.Extent -Message "$($left.Target.Extent.Text) は @{} で作られ、変数のキーで書き込まれている。大小文字を区別する表（New-CaseSensitiveHashtable）で作る"
    }
    # .Add($key, $value) での書き込みも同じ
    foreach ($invocation in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.InvokeMemberExpressionAst]))) {
        if ($invocation.Member.Extent.Text -ine 'Add') { continue }
        if ($invocation.Expression -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
        $tableName = $invocation.Expression.VariablePath.UserPath
        if (-not $literalTables.Contains($tableName) -or $splatted.Contains($tableName)) { continue }
        $arguments = @()
        if ($null -ne $invocation.Arguments) { $arguments = @($invocation.Arguments) }
        if ($arguments.Count -ne 2 -or $arguments[0] -is [System.Management.Automation.Language.StringConstantExpressionAst]) { continue }
        New-Finding -RuleName 'IdentifierTableLiteral' -Extent $invocation.Extent -Message "$($invocation.Expression.Extent.Text) は @{} で作られ、変数のキーで書き込まれている。大小文字を区別する表（New-CaseSensitiveHashtable）で作る"
    }
}

function Measure-AvoidWritingToParameter {
    <#
    .SYNOPSIS
        引数で受け取った表に書き込んでいないかを調べる。
    .DESCRIPTION
        表が大小文字を区別するかは、表を作った呼び出し元で決まり、受け取った関数の中からは
        見分けられません（IdentifierTableLiteral が追えるのは、同じファイルで @{} から作った表だけ）。
        受け取った引数を書き換えないことは、呼び出し元の値が知らないうちに変わるのを防ぐ
        一般的な決まりでもあります。表を作って返す関数は、自分の中で New-CaseSensitiveHashtable で作ります。

        添字での書き込みと、キーと値の 2 つを取る .Add() を見ます。1 引数の .Add() は対象外です
        （エラーを集める List に書き足す、意図した使い方があるため）。
        関数ごとに、その関数自身の引数だけを見ます。
    .PARAMETER ScriptBlockAst
        検査するスクリプト。PSScriptAnalyzer が渡します。
    .OUTPUTS
        [Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]]
    #>
    [CmdletBinding()]
    [OutputType([Microsoft.Windows.PowerShell.ScriptAnalyzer.Generic.DiagnosticRecord[]])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.ScriptBlockAst]$ScriptBlockAst)

    if (-not (Test-FileRoot -ScriptBlockAst $ScriptBlockAst)) { return }

    # 引数を持つ単位（関数と、スクリプト直下）ごとに、その単位の中の書き込みだけを見る
    $owners = @(Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.FunctionDefinitionAst])) + @($ScriptBlockAst)
    foreach ($owner in $owners) {
        $parameterAsts = @()
        if ($owner -is [System.Management.Automation.Language.FunctionDefinitionAst]) {
            if ($null -ne $owner.Body.ParamBlock) { $parameterAsts = @($owner.Body.ParamBlock.Parameters) }
            elseif ($null -ne $owner.Parameters) { $parameterAsts = @($owner.Parameters) }
        }
        elseif ($null -ne $owner.ParamBlock) {
            $parameterAsts = @($owner.ParamBlock.Parameters)
        }
        if ($parameterAsts.Count -eq 0) { continue }
        # 変数名は大小文字を区別しない
        $parameterNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($parameterAst in $parameterAsts) { [void]$parameterNames.Add($parameterAst.Name.VariablePath.UserPath) }

        $candidates = @(Find-Node -Ast $owner -Type ([System.Management.Automation.Language.AssignmentStatementAst])) +
        @(Find-Node -Ast $owner -Type ([System.Management.Automation.Language.InvokeMemberExpressionAst]))
        foreach ($node in $candidates) {
            # いちばん内側の関数がこの単位のものだけを見る（入れ子の関数は、その関数の引数で見る）
            $enclosing = $node.Parent
            while ($null -ne $enclosing -and $enclosing -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) { $enclosing = $enclosing.Parent }
            $ownerOfNode = if ($null -eq $enclosing) { $ScriptBlockAst } else { $enclosing }
            if (-not [object]::ReferenceEquals($ownerOfNode, $owner)) { continue }

            $target = $null
            if ($node -is [System.Management.Automation.Language.AssignmentStatementAst]) {
                if ($node.Left -is [System.Management.Automation.Language.IndexExpressionAst]) { $target = $node.Left.Target }
            }
            elseif ($node.Member.Extent.Text -ieq 'Add') {
                $arguments = @()
                if ($null -ne $node.Arguments) { $arguments = @($node.Arguments) }
                if ($arguments.Count -eq 2) { $target = $node.Expression }
            }
            if ($target -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
            if (-not $parameterNames.Contains($target.VariablePath.UserPath)) { continue }
            New-Finding -RuleName 'AvoidWritingToParameter' -Extent $node.Extent -Message "引数 $($target.Extent.Text) に書き込まない。受け取った表は呼び出し元のもので、大小文字を区別するかも分からない。表は関数の中で New-CaseSensitiveHashtable で作って返す"
        }
    }
}

function Measure-InexactShouldOperator {
    <#
    .SYNOPSIS
        大小文字を区別しない Should の比較を調べる。
    .DESCRIPTION
        -Be / -Match / -BeLike / -Contain / -BeIn と、-Throw のメッセージ照合は大小文字を区別せず、
        大小文字の不具合がテストをすり抜けます。-BeExactly / -MatchExactly / -BeLikeExactly と、
        tests/ShouldOperators.ps1 で足した -ContainExactly / -ThrowExactly を使います。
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
    $replacement['Be'] = 'BeExactly'
    $replacement['Match'] = 'MatchExactly'
    $replacement['BeLike'] = 'BeLikeExactly'
    $replacement['Contain'] = 'ContainExactly'
    $replacement['BeIn'] = 'ContainExactly（向きを逆にして）'
    foreach ($commandAst in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.CommandAst]))) {
        if ($commandAst.GetCommandName() -ine 'Should') { continue }
        $elements = @($commandAst.CommandElements)
        for ($elementIndex = 1; $elementIndex -lt $elements.Count; $elementIndex++) {
            $element = $elements[$elementIndex]
            if ($element -isnot [System.Management.Automation.Language.CommandParameterAst]) { continue }
            $name = $element.ParameterName
            if ($replacement.ContainsKey($name)) {
                New-Finding -RuleName 'InexactShouldOperator' -Extent $element.Extent -Message "Should -$name は大小文字を区別しない。-$($replacement[$name]) を使う"
                continue
            }
            if ($name -ine 'Throw') { continue }
            $hasPositionalMessage = $elementIndex + 1 -lt $elements.Count -and
            $elements[$elementIndex + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]
            $hasNamedMessage = @($elements | Where-Object -FilterScript {
                    $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -ieq 'ExpectedMessage' }).Count -gt 0
            if ($hasPositionalMessage -or $hasNamedMessage) {
                New-Finding -RuleName 'InexactShouldOperator' -Extent $element.Extent -Message 'Should -Throw のメッセージ照合は大小文字を区別しない。-ThrowExactly を使う'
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

function Get-OwnerScriptBlock {
    <#
    .SYNOPSIS
        節を直接含むスクリプトブロックを返す。
    .PARAMETER Ast
        調べる節。
    .OUTPUTS
        [System.Management.Automation.Language.ScriptBlockAst]
    #>
    [CmdletBinding()]
    [OutputType([System.Management.Automation.Language.ScriptBlockAst])]
    param([Parameter(Mandatory)] [System.Management.Automation.Language.Ast]$Ast)
    $node = $Ast.Parent
    while ($null -ne $node -and $node -isnot [System.Management.Automation.Language.ScriptBlockAst]) { $node = $node.Parent }
    return $node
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
        New-Finding -RuleName 'NativeExitCodeCheck' -Extent $commandAst.Extent -Message "$($commandAst.GetCommandName()) の直後で `$LASTEXITCODE を確かめる。想定どおりの 0 以外の終了コードを処理したら 0 に戻す"
    }
}

function Measure-NativeStderrRedirect {
    <#
    .SYNOPSIS
        $ErrorActionPreference が 'Stop' のまま、ネイティブコマンドの stderr をリダイレクトしていないかを調べる。
    .DESCRIPTION
        Windows PowerShell 5.1 は、リダイレクトした stderr の各行を NativeCommandError に変えます。
        'Stop' では、終了コードが 0 でも例外になります。stderr をリダイレクトしないか、
        その呼び出しを含むスクリプトブロックの中で $ErrorActionPreference = 'Continue' にします。
        呼び出しより前に Continue / SilentlyContinue / Ignore を代入していなければ指摘します。
        代入が無いときは、呼び出し元の 'Stop' を受け継ぐものとみなします。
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
    $errorStreams = @([System.Management.Automation.Language.RedirectionStream]::Error, [System.Management.Automation.Language.RedirectionStream]::All)
    $continuing = @('Continue', 'SilentlyContinue', 'Ignore')
    foreach ($commandAst in (Find-Node -Ast $ScriptBlockAst -Type ([System.Management.Automation.Language.CommandAst]))) {
        $redirectsError = @($commandAst.Redirections | Where-Object -FilterScript { $errorStreams -ccontains $_.FromStream }).Count -gt 0
        if (-not $redirectsError) { continue }
        if (-not (Test-NativeCommand -CommandAst $commandAst -LocalFunction $localFunction -ModuleFunction $moduleFunction)) { continue }

        # 内側のスクリプトブロックから順に、呼び出しより前の最後の代入を探す。
        $preference = $null
        $scope = Get-OwnerScriptBlock -Ast $commandAst
        while ($null -ne $scope -and $null -eq $preference) {
            $assignments = @(Find-Node -Ast $scope -Type ([System.Management.Automation.Language.AssignmentStatementAst]) | Where-Object -FilterScript {
                    $_.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                    $_.Left.VariablePath.UserPath -imatch '(^|:)ErrorActionPreference$' -and
                    $_.Extent.EndOffset -le $commandAst.Extent.StartOffset -and
                    [object]::ReferenceEquals((Get-OwnerScriptBlock -Ast $_), $scope)
                })
            if ($assignments.Count -gt 0) {
                $right = $assignments[-1].Right
                $preference = ''
                if ($right -is [System.Management.Automation.Language.CommandExpressionAst] -and
                    $right.Expression -is [System.Management.Automation.Language.StringConstantExpressionAst]) { $preference = $right.Expression.Value }
            }
            $scope = Get-OwnerScriptBlock -Ast $scope
        }
        # ActionPreference の名前は大小文字を区別しない。
        if ($continuing -icontains $preference) { continue }
        New-Finding -RuleName 'NativeStderrRedirect' -Extent $commandAst.Extent -Message "$($commandAst.GetCommandName()) の stderr を 'Stop' のままリダイレクトしない。5.1 は stderr の行を例外に変える。リダイレクトしないか、その呼び出しのスクリプトブロックで `$ErrorActionPreference = 'Continue' にする"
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
            New-Finding -RuleName 'CountOnScalar' -Extent $node.Extent -Message 'コマンドの結果は 1 つならその値、0 なら $null になり、StrictMode では .Count が例外になる。@() で囲んで受け取る'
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
            New-Finding -RuleName 'VariableNameCase' -Extent $variable.Extent -Message "`$$name は `$$($firstSpelling[$key]) と大小文字だけが違い、同じ変数になる。綴りを揃えるか、別の名前にする"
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
            New-Finding -RuleName 'SuppressionJustification' -Extent $attribute.Extent -Message 'SuppressMessageAttribute には Justification で抑止の理由を書く'
        }
    }
}

Export-ModuleMember -Function Measure-*
