@{
    # Information の PSUseOutputTypeCorrectly は、`return @(...)` の実行時の型（Object[]）が
    # [OutputType([string[]])] と異なるという指摘で、宣言を正しく保ったままでは解消できないため報告しない。
    # ParseError は Error とは別のレベルで、省くと構文エラーのあるファイルが指摘 0 件で通る。
    Severity = @('ParseError', 'Error', 'Warning')

    # 相対パスは、この設定ファイルの場所ではなく、実行時のカレントフォルダから解決される。リポジトリの直下で実行する前提。
    CustomRulePath      = @('tools\PSScriptAnalyzerRules\CodingRules.psm1')
    # CustomRulePath を指定すると、この設定が無い限り、既定のルールが警告なしに無効になる。
    IncludeDefaultRules = $true

    Rules = @{
        PSUseSingularNouns = @{
            Enable = $true
        }
        # Windows PowerShell 5.1 で動作しない構文を検出する。なお 5.1 で解析すると、&& や ?? は ParseError として報告される。
        PSUseCompatibleSyntax = @{
            Enable         = $true
            TargetVersions = @('5.1')
        }
        PSPlaceOpenBrace = @{
            Enable             = $true
            OnSameLine         = $true
            NewLineAfter       = $true
            IgnoreOneLineBlock = $true
        }
        PSPlaceCloseBrace = @{
            Enable             = $true
            NewLineAfter       = $true
            IgnoreOneLineBlock = $true
        }
        PSUseConsistentIndentation = @{
            Enable          = $true
            Kind            = 'space'
            IndentationSize = 4
        }
        # ハッシュテーブルの = を桁揃えしている箇所を指摘しないため、CheckOperator を無効にする。
        PSUseConsistentWhitespace = @{
            Enable         = $true
            CheckOpenBrace = $true
            CheckOpenParen = $true
            CheckOperator  = $false
            CheckSeparator = $true
        }
    }
}
