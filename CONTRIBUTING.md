# 開発への参加

TextDiff の開発と公開に必要な情報です。使い方は [README.md](README.md) にあります。

## 開発環境

| 名前 | バージョン | 用途 |
| :--- | :--- | :--- |
| Windows PowerShell | 5.1 | 実行環境 |
| Pester | 5.9.0 | 単体テスト |
| PSScriptAnalyzer | 1.25.0 | lint |
| [uv](https://docs.astral.sh/uv/) | 指定なし | lefthook の実行 |
| lefthook | `uv.lock` で固定 | Git の hook の実行。uv が取得するため、インストールは不要 |
| Microsoft.PowerShell.PSResourceGet | 1.2.0 | パッケージの作成と公開（CI だけで使う） |

1. 以下のコマンドを実行し、開発環境に必要なツールをインストールします。

```powershell
Install-Module -Name Pester -RequiredVersion 5.9.0 -Scope CurrentUser -Force -SkipPublisherCheck
Install-Module -Name PSScriptAnalyzer -RequiredVersion 1.25.0 -Scope CurrentUser -Force
winget install --id=astral-sh.uv -e
```

2. リポジトリの直下で以下のコマンドを実行し、hook を導入します。

```powershell
uv run --frozen lefthook install
```

導入すると、`git commit` のたびに次の検査が自動で動き、違反があるとコミットを中止します。

- ステージした PowerShell のファイルの lint
- 行末の余分な空白と、消し忘れたコンフリクトの印の検査（`git diff --cached --check`）

## テストとlint

新しい `powershell.exe -NoProfile` を起動し、リポジトリの直下で以下のコマンドを実行します。
<br>プロファイルや、実行中のセッションの状態の影響を受けないようにするためです。

```powershell
Import-Module -Name Pester -RequiredVersion 5.9.0
Invoke-Pester -Path .\tests
.\tools\Invoke-Lint.ps1
```

  - `Invoke-Pester` は、`tests/` のすべてのテストを実行します。最後の行に `Failed: 0` と表示されれば合格です。
  - `Invoke-Lint.ps1` は、Git が無視しないすべての `.ps1` / `.psm1` / `.psd1` を検査します。何も表示されなければ合格です。

## CI

PR で、[`.github/workflows/ci.yml`](.github/workflows/ci.yml) が次のジョブを実行します。

| ジョブ | 内容 |
| :--- | :--- |
| `test` | Pester |
| `lint` | PSScriptAnalyzer |
| `package` | パッケージを作成できることの確認 |

## コーディング規約

### コメント

- コメントは日本語で書きます。変更の経緯はコメントではなく、コミットメッセージに書きます。
- その実装を選んだ理由は、ヘルプではなく、該当するコードの直前のコメントに書きます。

### テストのルール

`tests/` のテストで、次の規約を検査します。<br>
lint では検査できない規約（ファイルどうしの対応や文字コードなど）を追加するときは、テストを追加し、この表に追記します。

#### `tests/TextDiff.Module.Tests.ps1`

| 規約 | 理由 |
| :--- | :--- |
| `TextDiff/Public/` と `TextDiff/Private/` は、1 ファイルに 1 関数だけを定義し、ファイル名を関数名と一致させる。関数の中でも関数を定義しない | 関数名だけでファイルを見つけられるようにする |
| 公開する関数は `TextDiff/Public/` に置き、`TextDiff.psd1` の `FunctionsToExport` と一致させる | 一致しないと、`Public/` にあるのに呼べない関数や、`Private/` にあるのに公開される関数ができる |
| `TextDiff.psd1` で公開するものは、ワイルドカードを使わずに列挙する。コマンドレット、変数、エイリアスは公開しない | `*` にすると、`Private/` に関数を追加しただけで公開範囲が広がる |
| `TextDiff.psd1` で、Windows PowerShell 5.1 専用（`PowerShellVersion = '5.1'`、`CompatiblePSEditions = @('Desktop')`）と宣言する | CI は 5.1 での動作だけを確認している |
| `TextDiff.psd1` に `LicenseUri` と `ProjectUri` を書く | PowerShell Gallery が表示する |
| `CHANGELOG.md` に、`ModuleVersion` と同じバージョンの見出しを書く | 公開したバージョンは上書きできないため、変更内容を公開前に書いておく |
| 関数ごとに `tests/<関数名>.Tests.ps1` を作る | テストのない関数を残さない |
| 関数を削除したら、そのテストファイルも削除する | 何を確認しているのか分からないテストが残る |
| モジュールの中では、StrictMode を有効にし、`$ErrorActionPreference` を `Stop` にする | 未定義の変数の参照や、コマンドの失敗を見逃さない |
| 呼び出し元の `$ErrorActionPreference` を変更しない | 利用者のスクリプトのエラー処理が変わる |
| モジュールは、`*.Tests.ps1` を読み込まない | 利用者の環境でテストのコードが実行される |
| モジュールは、角括弧を含むフォルダに置いても読み込めるようにする | `-Path` は角括弧をワイルドカードとして解釈し、ファイルを見つけられない。`-LiteralPath` を使う |

#### `tests/FileEncoding.Tests.ps1`

| 規約 | 理由 |
| :--- | :--- |
| `.ps1` / `.psd1` / `.psm1` は、BOM 付きの UTF-8 で保存する。BOM は 1 つだけにする | BOM が無いと、日本語の Windows PowerShell 5.1 は ANSI として読み、文字化けする。2 つあると、2 つ目が普通の文字として読まれ、構文エラーになる |
| `.md` / `.yml` / `.yaml` / `.html` / `.json` は、BOM なしの UTF-8 で保存する | `.yml` と `.json` は、BOM があると解析に失敗する |
| 改行コードは LF にする | Git は改行コードを変換しない設定（`.gitattributes`）のため、CRLF が混ざるとそのまま記録される |
| ファイルの末尾は改行で終える | 末尾に追記したときに、変更していない行も差分に出る |
| 行末に空白を残さない（`.md` を除く） | 見えない差分の原因になる。`.md` は、行末の 2 つの空白が改行を表すため除く |

#### `tests/CommentBasedHelp.Tests.ps1`

| 規約 | 理由 |
| :--- | :--- |
| すべての関数（テストの補助関数と、関数の中で定義した関数を含む）に、`.SYNOPSIS` と、すべての引数の `.PARAMETER` を書く。実在しない引数を書かない | 読む人はヘルプを信じるため、書いていない引数は存在しないと受け取られる |
| 値を `return` する関数には、`.OUTPUTS` に戻り値を書く | 実装を読まなくても、戻り値の型と形が分かるようにする |
| 公開する関数には、`.EXAMPLE` を 1 つ以上書く | インストールした人が最初に読むのは、`Get-Help` の使用例である |

#### `tests/Workflow.Tests.ps1`

| 規約 | 理由 |
| :--- | :--- |
| ワークフローの `run:` に、ASCII 以外の文字を書かない | Windows PowerShell 5.1 が文字コードを誤って読み、文字化けや構文エラーになる |
| ワークフローの `run:` を持つステップは、`shell: powershell` を指定する | 省略すると PowerShell 7 で動き、5.1 での動作を確認できない |
| モジュールのバージョンは、ワークフロー、`tools/Invoke-Lint.ps1`、`tests/CodingRules.Tests.ps1` で、「開発環境」の表と一致させる | 手元と CI でバージョンが異なると、片方だけで失敗する |

### lintの既定ルール

- PSScriptAnalyzer の既定のルールのうち、重大度が `Error` と `Warning` のルールで検査します。各ルールの内容は、[PSScriptAnalyzer のルールの一覧](https://learn.microsoft.com/ja-jp/powershell/utility-modules/psscriptanalyzer/rules/readme)を参照してください。
- 初期設定で無効のルールのうち、有効にしているものとその設定は、`PSScriptAnalyzerSettings.psd1` にあります。
- `IdentifierTableLiteral` に従って `[hashtable]::new([System.StringComparer]::Ordinal)` を使うと、既定の `PSUseLiteralInitializerForHashtable` の違反になります。作成する関数を 1 つ用意し、そこで抑止します。

### lintのカスタムルール

- 既定のルールに加えて、`tools/PSScriptAnalyzerRules/CodingRules.psm1` のカスタムルールで、次の規約を検査します。
- 例外的にルール違反を認める場合は、必要な関数やスクリプトに `SuppressMessageAttribute` を付け、`Justification` に理由を書きます。
- 機械で検査できる規約を追加するときは、カスタムルールとそのテストも追加し、この表に追記します。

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
| `FileEncodingParameter` | `Get-Content` / `Set-Content` / `Add-Content` / `Out-File` / `Import-Csv` / `Export-Csv` には `-Encoding` を付ける。スプラッティングを使う呼び出しは除く | 5.1 の既定の文字コードはコマンドごとに異なり、BOM のない UTF-8 は ANSI として読まれて文字化けする |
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

- `ConvertTo-DiffText` はコンソールに出力せず、色と「N行省略」などの文言も戻り値に含めません。表示方法は呼び出し側が決定します。

## Issue と PR

- 不具合の Issue には、再現する入力、期待する結果、実際の結果、`$PSVersionTable.PSVersion` の値を書きます。
- 公開する関数の引数や戻り値の形を変える場合は、実装の前に Issue で相談します。利用者のスクリプトが動かなくなるためです。
- PR は、対応する Issue を `Closes #<番号>` で結び付けます。
- 不具合を修正する PR には、その不具合を再現するテストを追加します。
- CI がすべて成功してからマージします。

## バージョン

[セマンティック バージョニング](https://semver.org/lang/ja/) に従います。公開 API は、公開する関数の名前、引数、戻り値の形と、生成する HTML です。

## 公開手順

`v` で始まるタグを push すると、[`publish.yml`](.github/workflows/publish.yml) がテストを実行し、成功すると PowerShell Gallery に公開します。一度公開したバージョンは、上書きも削除もできません。

1. PR で、`TextDiff/TextDiff.psd1` の `ModuleVersion` を更新し、`CHANGELOG.md` にそのバージョンの見出しと変更内容を追加します
2. PR をマージした後、`main` の最新のコミットに `v<ModuleVersion>` のタグ（例: `v1.0.3`）を付けて push します
