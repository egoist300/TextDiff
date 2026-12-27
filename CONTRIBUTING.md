# 開発への参加

TextDiff の開発と公開に必要な情報です。使い方は [README.md](README.md) にあります。

## 開発環境

Windows PowerShell 5.1 だけを対象とします。次のツールとモジュールを使います。Pester と PSScriptAnalyzer のバージョンは、CI も同じです。

| 名前 | バージョン | 用途 |
| :--- | :--- | :--- |
| Pester | 5.9.0 | テスト |
| PSScriptAnalyzer | 1.25.0 | 静的解析と、カスタムルールのテスト |
| [uv](https://docs.astral.sh/uv/) | 指定なし | lefthook の実行 |
| lefthook | `uv.lock` で固定 | Git の hook の実行。uv が取得するため、インストールは不要 |
| Microsoft.PowerShell.PSResourceGet | 1.2.0 | パッケージの作成と公開（CI だけで使う） |

```powershell
Install-Module -Name Pester -RequiredVersion 5.9.0 -Scope CurrentUser -Force -SkipPublisherCheck
Install-Module -Name PSScriptAnalyzer -RequiredVersion 1.25.0 -Scope CurrentUser -Force
winget install --id=astral-sh.uv -e
```

uv をインストールしたら、新しいターミナルを開き、リポジトリの直下で hook を導入します。コミットの前に、ステージしたファイルの静的解析と `git diff --cached --check` を実行します。

```powershell
uv run --frozen lefthook install
```

- モジュールのバージョンを範囲で指定すると、マシンによって別のバージョンが入るため、1 つに固定します。変更するときは、`.github/workflows/` の各ワークフローと `tools/Invoke-Lint.ps1` も合わせて変更します
- Pester に `-SkipPublisherCheck` が必要なのは、Windows に同梱されている 3.4.0 と署名者が異なるためです。3.4.0 は使いませんが、削除もしません

## テストと静的解析

新しい `powershell.exe -NoProfile` を起動し、リポジトリの直下で実行します。プロファイルや、実行中のセッションの状態の影響を受けないようにするためです。

```powershell
Import-Module -Name Pester -RequiredVersion 5.9.0
Invoke-Pester -Path .\tests
.\tools\Invoke-Lint.ps1
```

- テストは、最後の行が `Failed: 0` なら合格です
- `Invoke-Lint.ps1` は、Git が無視しないすべての `.ps1` / `.psm1` / `.psd1` を検査します。合格すると何も表示せず、終了コード 0 で終わります
- 静的解析の設定ファイルは、カスタムルールを相対パスで指定しています。リポジトリの直下以外で実行すると、カスタムルールを読み込めません

## CI

Pull Request で、[`.github/workflows/ci.yml`](.github/workflows/ci.yml) が次のジョブを実行します。

| ジョブ | 内容 |
| :--- | :--- |
| `test` | Pester |
| `lint` | PSScriptAnalyzer |
| `package` | パッケージを作成できることの確認 |

- 開発機と同じ Windows PowerShell 5.1 で動かすため、`shell: powershell` を指定します。`pwsh` は PowerShell 7 です
- `run:` の中に日本語を書きません。BOM のない一時ファイルに書き出され、文字化けします

## コーディング規約

括弧内は、その規約を検査するテストです。

### ファイルの構成と文字コード

- 1 ファイルに 1 関数を定義し、ファイル名を関数名と一致させます。公開する関数は `TextDiff/Public/` に置き、`TextDiff.psd1` の `FunctionsToExport` と一致させます。それ以外の関数は `TextDiff/Private/` に置きます（`tests/TextDiff.Module.Tests.ps1`）
- 関数ごとに `tests/<関数名>.Tests.ps1` を作ります（`tests/TextDiff.Module.Tests.ps1`）
- `.ps1` `.psd1` `.psm1` は BOM 付きの UTF-8、`.md` `.yml` `.json` は BOM なしの UTF-8 で保存します。改行コードはすべて LF にします（`tests/FileEncoding.Tests.ps1`）

### ヘルプとコメント

- すべての関数（テストの補助関数と、関数の中で定義した関数を含む）は、すべての引数にヘルプを書きます。公開する関数には `.EXAMPLE` を 1 つ以上書きます（`tests/CommentBasedHelp.Tests.ps1`）
- ヘルプには、関数の動作、各引数の意味、戻り値を書きます。その実装を選んだ理由は、ヘルプではなく、該当するコードの直前のコメントに書きます
- コメントは日本語で書きます。変更の経緯はコメントではなく、コミットメッセージに書きます

### 静的解析のルール

既定のルールに加えて、`tools/PSScriptAnalyzerRules/CodingRules.psm1` のカスタムルールで、次の規約を検査します。テストを含む、すべてのスクリプトが対象です。各ルールが違反を検出することは、`tests/CodingRules.Tests.ps1` が確認します。

- ルールを設定ファイルで無効にしません。新しく書いたコードの違反も見逃すためです。違反が必要な関数やスクリプトに `SuppressMessageAttribute` を付け、`Justification` に理由を書きます
- 機械で検査できる規約を追加するときは、カスタムルールとそのテストも追加し、この表に書きます

| ルール | 規約 | 理由 |
| :--- | :--- | :--- |
| `ScriptVersionHeader` | `.ps1` と `.psm1` は、1 行目を `#Requires -Version 5.1`、2 行目を空行にする | 5.1 より古いバージョンでは、構文の違いで失敗する前に止まる。空行が無いと、直後に書いたヘルプを `Get-Help` が認識しない |
| `StandaloneScriptHeader` | 単独で実行するスクリプトには、すべての引数を書いたヘルプを付ける | 使い方を `Get-Help` で確かめられるようにする |
| `AvoidLineContinuation` | バッククォート（`` ` ``）で行を継続しない | 行末に空白が 1 つ入るだけで継続が切れる。長い呼び出しはスプラッティングにする |
| `AvoidSingleLetterVariable` | 1 文字の変数名を使わない（`$_` などの自動変数を除く） | 呼んだコマンドが同名の変数を上書きしうる（`Invoke-Pester` は `$p` を上書きする） |
| `VariableNameCase` | 同じ範囲（関数か `param()` を持つスクリプトブロック、その外ならファイル）で、大文字と小文字だけが違う変数名を使わない | 変数名は大文字と小文字を区別しないため、`$Result` と `$result` は同じ変数になる |
| `AvoidBoolParameter` | `[bool]` の引数を作らない。`[switch]` を使う | `-Flag` と書けない。値で渡すときは `-Flag:$value` と書く |
| `AvoidPositionalArgument` | 引数は名前付きで渡す。Pester の構文（`It` `Should` `Mock` など）とネイティブコマンドは除く | 引数の並びが変わったときに、黙って別の引数に入る |
| `FormatOperatorInMethodArgument` | メソッドの引数の `-f` は括弧で囲む | 囲まないと `,` がメソッドの引数の区切りになる |
| `AvoidStartProcess` | `Start-Process` でコンソールのプログラムを動かさない | 引数の引用と終了コードが壊れる。`&` か `ProcessStartInfo` を使う |
| `ImplicitCaseComparison` | 比較演算子は `-ceq` / `-ieq` のように `c` か `i` を付ける。数値、`$null`、真偽値の定数と比べる `-eq` と `-ne` は除く | PowerShell は既定で大文字と小文字を区別しない。書き手が決めないと、比較の規則が場所ごとにばらつく |
| `SwitchWithoutCaseSensitive` | `switch` には `-CaseSensitive` を付ける | 同上 |
| `ValidateSetIgnoreCase` | `ValidateSet` には `IgnoreCase = $false` を付ける | 同上 |
| `CommandWithoutCaseSensitive` | `Sort-Object` / `Group-Object` / `Select-String` / `Compare-Object` には `-CaseSensitive` を付ける | 同上 |
| `StringComparisonMethod` | `StartsWith` / `EndsWith` / `IndexOf` / `LastIndexOf` には `StringComparison` を渡す。リストの検索は `[array]::IndexOf(@($list), $item)`、大文字と小文字の変換は `ToLowerInvariant()` / `ToUpperInvariant()` を使う | 文字列の `IndexOf` と `ToLower()` は、実行する環境のカルチャで結果が変わる。リストの `IndexOf` とは書き方から見分けられない |
| `PSObjectPropertyIndexer` | JSON のキーを `PSObject.Properties['名前']` で読まない。`Find-JsonProperty` を使う | 添字は大文字と小文字を区別せず、`"Hosts"` が `hosts` として読まれる |
| `IdentifierTableLiteral` | `@{}` / `[ordered]@{}` で作った表に、変数のキーで書き込まない（`.Add()` も同じ）。名前を引く表は `[hashtable]::new([System.StringComparer]::Ordinal)` で作る | `@{}` はキーの大文字と小文字を区別しない。スプラッティングに使う表は、キーが引数名なので除く |
| `AvoidWritingToParameter` | 引数で受け取った表に書き込まない（添字と、引数 2 つの `.Add()`）。表は関数の中で作って返す | 受け取った表が大文字と小文字を区別するかは呼び出し元で決まり、関数の中からは分からない |
| `NativeExitCodeCheck` | ネイティブコマンドと同じ文か次の文で、`$LASTEXITCODE` を確かめる。想定どおりの 0 以外の終了コードを処理したら `$global:LASTEXITCODE = 0` に戻す | ネイティブコマンドは失敗しても例外を出さない。残った終了コードは、`exit $LASTEXITCODE` で終わる呼び出し元（CI の `shell: powershell`）が失敗とみなす |
| `NativeStderrRedirect` | `$ErrorActionPreference` が `'Stop'` のまま、ネイティブコマンドの stderr をリダイレクトしない。その呼び出しを `& { $ErrorActionPreference = 'Continue'; ... }` の中に入れる | 5.1 は、リダイレクトした stderr の各行を例外に変え、終了コードが 0 でも止まる |
| `CountOnScalar` | コマンドレットの結果に `.Count` を使うなら、`@()` で囲んで受け取る | 結果が 1 つならその値、0 なら `$null` になり、`Set-StrictMode` の下では `.Count` が例外になる |
| `InexactShouldOperator` | `Should` は `-BeExactly` / `-MatchExactly` / `-BeLikeExactly` / `-ContainExactly` / `-ThrowExactly` を使う | `-Be` などは大文字と小文字を区別せず、不具合がテストをすり抜ける。`-ContainExactly` と `-ThrowExactly` は Pester に無いため、`tests/ShouldOperators.ps1` で追加している |
| `SuppressionJustification` | `SuppressMessageAttribute` には `Justification` で理由を書く | 誤検知なのか、直すのを避けたのかが後から分からない |

### TextDiff の規約

- モジュールは、コンソールの色と、HTML の見出し以外の文言を持ちません。色と文言（`OmittedCount` から作成する「N 行省略」の行など）は呼び出し側で指定します
- JSON を読む処理はまだありません。追加するときは、`Find-JsonProperty` も追加します

## テストの書き方

- Pester 5 の構文で書きます。補助関数は `BeforeAll` の中で定義します。`Context` の直下に定義した関数は、テストの実行時には見えません
- 非公開の関数は、モジュールを読み込み、`InModuleScope TextDiff { }` の中で呼びます
- モジュール全体の検査は `tests/TextDiff.Module.Tests.ps1` に置きます

## Issue と Pull Request

- 不具合の報告には、再現する入力、期待する結果、実際の結果、`$PSVersionTable.PSVersion` の値を記載する
- 公開する関数の引数や戻り値の形を変更する場合は、先に Issue で相談する
- 不具合を修正する Pull Request には、その不具合を再現するテストを追加する
- Pull Request は main に対して作成し、CI（テスト、静的解析、パッケージの作成の確認）が成功していることを確認する

## バージョンの付け方

公開する範囲（公開する 3 つの関数、その引数、戻り値の形、生成する HTML）について、セマンティック バージョニングに従います。

- メジャー: 呼び出し側の変更が必要な変更（引数の削除や名前の変更、戻り値の形の変更）
- マイナー: 引数、関数、`ConvertTo-DiffHtml` のセクションの省略可能なキーの追加
- パッチ: それ以外

## 公開手順

メンテナーが実行する手順です。

### 初回の準備

PowerShell Gallery で API キーを作成し、リポジトリの Secrets に `PSGALLERY_API_KEY` として登録します。API キーは、対象のパッケージを TextDiff に限定し、公開（Push）の権限だけを付与します。

### バージョンごとの手順

1. `TextDiff/TextDiff.psd1` の `ModuleVersion` を更新し、`CHANGELOG.md` にそのバージョンの見出しと変更内容を追加する
2. main にマージした後、`v<バージョン>` のタグ（例: `v1.0.1`）を push する

タグを push すると、`.github/workflows/publish.yml` がテストを実行し、成功した場合に PowerShell Gallery へ公開します。タグと `ModuleVersion` が一致しない場合は公開しません。
一度公開したバージョンは上書きも削除もできないため、手順 1 の内容を確認してからタグを push します。
