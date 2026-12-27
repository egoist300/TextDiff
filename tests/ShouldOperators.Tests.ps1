#Requires -Version 5.1

# 組み込みの -Contain と -Throw のメッセージ照合は大小文字を区別しない。
# 足した比較が区別すること、そして組み込みと同じく合格・不合格を決めることを確かめる。
# 不合格は Should が例外を投げることで表れるので、-Throw（メッセージなし）で受ける。

BeforeAll {
    Set-StrictMode -Version 3.0
    . (Join-Path -Path $PSScriptRoot -ChildPath 'ShouldOperators.ps1')
}

Describe "Should -ContainExactly" {

    It "大小文字まで一致する要素があれば合格する" {
        @('stg', 'prd') | Should -ContainExactly 'prd'
    }

    It "大小文字だけ違う要素では不合格にする" {
        { @('stg', 'PRD') | Should -ContainExactly 'prd' } | Should -Throw
    }

    It "-Not では、大小文字だけ違う要素は含まないとみなす" {
        @('stg', 'PRD') | Should -Not -ContainExactly 'prd'
        { @('prd') | Should -Not -ContainExactly 'prd' } | Should -Throw
    }

    It "要素が 1 つだけでも判定できる" {
        'prd' | Should -ContainExactly 'prd'
    }
}

Describe "Should -ThrowExactly" {

    It "メッセージが大小文字まで一致すれば合格する" {
        { throw '知らないキーがあります: Hosts' } | Should -ThrowExactly '*キー*Hosts'
    }

    It "大小文字だけ違うメッセージでは不合格にする" {
        { { throw 'unknown key: Hosts' } | Should -ThrowExactly '*hosts' } | Should -Throw
    }

    It "何も投げなければ不合格にする" {
        { { $null = 1 } | Should -ThrowExactly '*' } | Should -Throw
    }

    It "不合格のとき、実際のメッセージを添える" {
        $failure = { { throw 'actual message' } | Should -ThrowExactly 'expected' } | Should -Throw -PassThru

        $failure.Exception.Message | Should -BeLikeExactly "*but the message was 'actual message'*"
    }

    It "-Not では、何も投げなければ合格する" {
        { $null = 1 } | Should -Not -ThrowExactly
        { { throw 'x' } | Should -Not -ThrowExactly } | Should -Throw
    }
}
