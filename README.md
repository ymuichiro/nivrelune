# Nivrelune ベータ

Apple Silicon・macOS 15以降で使える仮想マイクです。登録した声を優先し、周囲の声を抑えます。

[インストール・初期設定・更新・アンインストールの手順](SETUP.ja.md)

1. GitHub Releases の pkg をインストールし、Nivrelune を開きます。声の登録などでマイクへのアクセスを求められたら許可します。
2. メニューバーで物理マイクを選び、静かな場所で自分の声を登録します。
3. 「録音・比較」で5秒間話し、原音と分離後の音を再生して効果を確認します。
4. 処理を開始し、通話アプリの入力に「Nivrelune Mic」を選びます。使い終えたら停止します。

**分離が止まると、CPUで復旧する間は周囲の音を含む原音が通話相手に届きます。** 確実に音を止めるには通話アプリのミュートを使ってください。

音声はMac内で処理します。声の特徴は暗号化して保存し、比較録音はアプリ終了時に消えます。MLXは設定でオフにできます。

更新はGitHub Releasesで自動確認します。音声や声の特徴は送信しません。設定で自動確認をオフにしたり、終了時の自動インストールを有効にしたりできます。初回とドライバの導入・更新には管理者認証が必要です。通常はユーザーごとのアプリだけを更新します。1.2.0 ベータからは初回のみ新しい pkg を手動で導入してください。

削除するには登録した声を削除し、アプリを終了して `Uninstall.command` を実行します。

ソースからのビルドにはXcodeとRustが必要です。`bash Tests/e2e.sh prepare` で依存ファイルを取得し、テストとローカルビルドを実行します。

UI は `NotelligentUI` 1.0.0 を Swift Package Manager で取得し、`Package.resolved` で固定します。静的ライブラリとして既存の Swift コンパイラでのアプリビルドに組み込むため、macOS 15 の対応条件と SDK を維持します。

依存ファイルを取得済みなら `NL_OFFLINE=1 bash build.sh local` でオフラインビルドできます。共通UIの Git キャッシュがない場合は、同じタグ（コミット `a35d4673d877dbb071a5ac4aeb6deaddf57a62db`）を保存したローカルミラーを指定します。

```sh
ui_mirror=/path/to/notelligent-ui.git
NL_OFFLINE=1 GIT_CONFIG_COUNT=1 \
  GIT_CONFIG_KEY_0="url.file://$ui_mirror/.insteadOf" \
  GIT_CONFIG_VALUE_0=https://github.com/ymuichiro/notelligent-ui.git \
  bash build.sh local
```

UI と制御状態の試験には合成データを使用し、実機のマイク・仮想ドライバ・更新サービスを起動しません。

<details><summary>配布者向け</summary>

共通処理は `Updates/`、ドライバの判定は `App/NivreluneUpdatePolicy.swift` にあります。ドライバ変更時だけドライバのビルド番号を増やします。他のアプリでは配布先と鍵を替え、ドライバ不要なら `appcast.py` の `--driver-plist` と `--pkg` を省略します。

Sparkle の鍵はアプリごとに用意し、GitHub Actions のリポジトリ Secrets に公開鍵 `SPARKLE_PUBLIC_ED_KEY` と秘密鍵 `SPARKLE_PRIVATE_ED_KEY` を設定します。公開鍵はビルドと署名時の検証に使い、秘密鍵は署名ジョブの署名ステップだけで使用します。ローカル署名には Bundle ID をアカウント名とするキーチェーンの鍵、または `SPARKLE_PRIVATE_KEY_FILE` を使います。公開鍵のないローカル版は更新を無効にします。署名検証に失敗したフィードは期限にかかわらず拒否します。鍵を失った場合は、新しい署名済みインストーラによる手動移行が必要です。

初回の鍵の準備は、承認後に `build/sparkle/bin/generate_keys --account jp.nivrelune.app` を実行します。既存の鍵は `-p` で公開鍵を確認できます。秘密鍵は同じコマンドの `-x` で所有者だけが読める一時ファイルに書き出し、Actions Secrets に登録後に削除します。秘密鍵を Git やログに記録しません。公開後は同じ鍵を保持します。

ローカルの正式ビルドには `APPLE_TEAM_ID`、`APP_SIGN_ID`、`INSTALLER_SIGN_ID`、`NOTARY_PROFILE` と `SPARKLE_PUBLIC_KEY` が必要です。`bash build.sh release` は署名と Apple 公証を行います。Actions はリポジトリ変数 `APPLE_TEAM_ID` と Sparkle の公開鍵を内部ビルド変数 `SPARKLE_PUBLIC_KEY` に渡します。

GitHub の `apple-signing` 環境を作成し、承認者と `main` ブランチの制限を設定します。Apple Developer の署名・公証用資格情報は、その環境の Secrets に設定します。署名ステップでだけ使用し、一時キーチェーンと鍵ファイルは処理後に削除します。

| Secret | 値 |
| --- | --- |
| `APPLE_APP_P12_BASE64` | Developer ID Application の証明書と秘密鍵を含む `.p12` の Base64 |
| `APPLE_APP_P12_PASSWORD` | 上記 `.p12` のパスワード |
| `APPLE_INSTALLER_P12_BASE64` | Developer ID Installer の証明書と秘密鍵を含む `.p12` の Base64 |
| `APPLE_INSTALLER_P12_PASSWORD` | 上記 `.p12` のパスワード |
| `APPLE_NOTARY_KEY_BASE64` | Apple 公証に使用する App Store Connect チーム API キー `.p8` の Base64 |
| `APPLE_NOTARY_KEY_ID` | チーム API キーの Key ID（英大文字・数字の10文字） |
| `APPLE_NOTARY_ISSUER_ID` | チーム API キーの Issuer ID（UUID） |

`bash build.sh release` の出力先の `publishing/` 一式を同じタグの GitHub Release の下書きに添付する場合は、タグと `main` が同じコミットを指していることを確認し、`gh workflow run verify-signed-draft.yml --ref main -f tag=vX.Y.Z` を実行します。このワークフローは Apple 署名・公証、Sparkle 署名、タグのメタデータ、配布ファイルのハッシュを検証します。GitHub の下書き取得に必要な書き込み権限は取得・照合ジョブに限り、検証ジョブは読み取り権限で動作します。検証した成果物を照合してから下書きを公開し、Latest に指定します。下書きとプレリリースは自動配信されません。

</details>
