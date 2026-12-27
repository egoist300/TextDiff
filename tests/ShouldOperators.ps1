#Requires -Version 5.1

# Pester に、大小文字を区別する比較を足す。
#
# Pester 5 の Should -Contain / -BeIn と、-Throw のメッセージ照合は大小文字を区別しない。
# 区別する版が Pester に無いので、Pester 自身の拡張の仕組み（Add-ShouldOperator）で足す。
# 使い方は組み込みの比較と同じ:
#   $list | Should -ContainExactly 'prd'
#   { Get-Config } | Should -ThrowExactly '*知らないキー*Hosts*'
#
# ModuleState.ps1 から読み込むので、各テストファイルの BeforeAll で登録される。
# 同じ中身での登録は何度繰り返しても受け付けられる（Pester 5.9.0 で確認）。

# -SupportsArrayInput が無いと、パイプラインの要素が 1 つずつ渡され、最初の要素だけで判定される
Add-ShouldOperator -Name ContainExactly -SupportsArrayInput -Test {
    param($ActualValue, $ExpectedValue, [switch]$Negate, [string]$Because)

    $contains = @($ActualValue) -ccontains $ExpectedValue
    $succeeded = if ($Negate) { -not $contains } else { $contains }
    $failureMessage = ''
    if (-not $succeeded) {
        $expectation = if ($Negate) { 'not to contain' } else { 'to contain' }
        $reason = if ($Because) { " because $Because" } else { '' }
        $failureMessage = "Expected collection @($(@($ActualValue) -join ', ')) $expectation '$ExpectedValue' (case-sensitive)$reason."
    }
    return [PSCustomObject]@{ Succeeded = $succeeded; FailureMessage = $failureMessage }
}

Add-ShouldOperator -Name ThrowExactly -Test {
    param($ActualValue, $ExpectedValue, [switch]$Negate, [string]$Because)

    $reason = if ($Because) { " because $Because" } else { '' }
    if ($ActualValue -isnot [scriptblock]) {
        return [PSCustomObject]@{ Succeeded = $false; FailureMessage = "Should -ThrowExactly にはスクリプトブロックを渡す$reason." }
    }

    $thrown = $false
    $message = $null
    try {
        $null = & $ActualValue
    }
    catch {
        $thrown = $true
        $message = $_.Exception.Message
    }

    if ($Negate) {
        $failureMessage = if ($thrown) { "Expected no exception to be thrown$reason, but '$message' was thrown." } else { '' }
        return [PSCustomObject]@{ Succeeded = -not $thrown; FailureMessage = $failureMessage }
    }
    if (-not $thrown) {
        return [PSCustomObject]@{ Succeeded = $false; FailureMessage = "Expected an exception with message like '$ExpectedValue' (case-sensitive) to be thrown$reason, but no exception was thrown." }
    }
    # メッセージを指定しなければ、何か投げれば合格（組み込みの -Throw と同じ）
    $matched = [string]::IsNullOrEmpty($ExpectedValue) -or ($message -clike $ExpectedValue)
    $failureMessage = if ($matched) { '' } else { "Expected an exception with message like '$ExpectedValue' (case-sensitive) to be thrown$reason, but the message was '$message'." }
    return [PSCustomObject]@{ Succeeded = $matched; FailureMessage = $failureMessage }
}
