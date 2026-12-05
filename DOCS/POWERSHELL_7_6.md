# PowerShell実行環境・起動・更新仕様

## 対象と選択方針（2026-12-05）

Windows版PowerShell **7.6 LTSおよび7.7以降の7.x安定版**をサポートする。
5.x、7.5以下、8.x、Preview/RCは処理開始前に拒否する。.NETはPowerShell同梱版を使い、10固定にはしない。
全BATはWindows標準のWindows PowerShell 5.1を**検出専用**に使う。変換・裁断・更新は選択したpwshで実行する。

共通検出はProgram Files（x64/x86/ARM64）のPowerShell配下、PowerShellCoreのHKLM/HKCUインストール情報、現在のPSHOME、PATH上の全pwsh.exeを調べる。
各候補をNoProfileで起動し、実際のバージョン・Core/Windows・Prereleaseを確認する。実行不能、タイムアウト、未対応版、Preview/RCを除外し、対応する安定版の最大バージョンを選ぶ。同版は絶対パス順で決定する。
PATH先頭の古いpwshや別パスのPreviewだけで判定を打ち切らない。Previewしかない場合は安定版の導入を案内する。
ZIP版など任意の場所では環境変数BOOKCONVERTER_PWSHにpwsh.exeの絶対パスを指定できる。この明示指定を優先し、未対応なら代替せずエラーにする。
Windows Terminalには既定プロファイルや単なるpwsh名でなく、検出した正確なexeの絶対パスを渡す。入力パスは従来どおりUTF-16LEのEncodedCommandで保持する。

## 更新と旧版からの初回移行

新しいUpdate-BookConverter.batも共通検出経由で更新する。PowerShell自体のインストール・更新はしない。
更新アーカイブは起動・裁断・更新本体と共通検出の必須ファイルを検証してから適用し、失敗時はロールバックする。tools/、.git/、入力・既存出力・個人ファイルを保護する。
旧BAT・旧アップデーターは7.6固定のため、7.7しかないPCで自分自身を更新できない。初回は次の手順で切り替える。

1. すべてのBookConverterを終了する。
2. この変更がmainにマージされた後、[main ZIP](https://github.com/irorisan/BookConverter/archive/refs/heads/main.zip)をダウンロードし、新しい別フォルダへ展開する。
3. 既存のtools/を新フォルダへコピーする。原本・出力は移動する必要がない。ショートカットやドラッグ先を新BATへ切り替え、旧BATは使用しない。
4. 安定版7.6以上の7.xを導入済みなら新BATを起動できる。独自ZIP配置ではBOOKCONVERTER_PWSHを指定する。
5. 以後は新しいUpdate-BookConverter.batを使う。Gitクローン利用者は作業変更を保護してmainをpullする。

旧版が7.6で起動できる場合は旧アップデーターからの更新も可能。新規ファイルを含むmain ZIPをコピーする旧方式で共通検出も配置される。不要な旧BATの自動削除は行わない。

## 検証・受け入れ条件

Docs First → 失敗する回帰テスト → 実装の順で進める。
境界値（5.1/7.5/7.6/7.7/将来の7.x/8.0）、Preview拒否、最新安定版選択、重複・壊れた候補、PATH汚染、明示指定、5.1検出専用起動、Terminalへの正確なexe、漫画/雑誌/裁断/更新の接続を検証する。
CIは公式Windows x64 ZIPのSHA-256を照合した**7.6.10 / 7.7.0**のマトリクスで既存quality一式を実行し、両方の成功を集約したqualityを必須とする。runner既定版は導入専用にする。
文字コードはUTF-8、5.1から読む検出スクリプトはASCIIに限定する。変換結果、ZIP64、原本保護、70MiB判定、既存の合成素材検証は維持する。
模擬EXE依存の旧エンコーダーテストは復活させない。実NVENC/avifenc/dwebp/WinRARのE2E、ExplorerドロップとTerminal新窓、ARM64/Store版は別途実機確認する。
