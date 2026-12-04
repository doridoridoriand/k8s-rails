# k8s-rails 設計書

- 文書番号: KBR-DESIGN-001
- 版: 0.1.25（案）
- 日付: 2026-11-07
- 対象リポジトリ: k8s-rails（本設計の実装先）
- ライセンス: MIT（LICENSE は main に既存）

---

## 1. 目的

Rails アプリが Kubernetes API を扱う際の**接続・CRD アクセス・障害処理の規約層**を
gem（`k8s-rails`）として提供する。

起点となった実際の Rails アプリ実装には、公式 `kruby` クライアントを
Rails アプリで実運用する過程で得られた知見が実装として固定されている:

| # | 知見（実運用で確認済み） |
|---|---|
| K1 | in-cluster（ServiceAccount）と KUBECONFIG の接続自動切替は `Kubernetes::Configuration.default_config` が担うが、**kruby 1.36 では in-cluster 時の `api_key['authorization']`（Bearer トークン）が `auth_settings` が読む `api_key['BearerToken']` に書かれず、Authorization ヘッダが欠落して 401 になる**。この橋渡しを忘れると本番（in-cluster）で必ず失敗する |
| K2 | kruby はシンボルキーの Hash を返す。Rails 側（JSON/ビュー）では文字列キーで扱うため、文字列キーへの統一変換が必須（gem 内部で処理: ActiveSupport 存在時は `deep_stringify_keys`、無ければ純 Ruby の再帰変換。Rails 無し環境でも成立、§5.2） |
| K3 | クラスタが到達不能な場合、呼び出し側（ビュー等）が生の `kruby` 例外を扱うと 500 になる。接続不能 / リソース不在 / API エラーを**gem 側の例外体系**で格納し、Rails 側はそれを素通し表示できる規約が必要 |
| K4 | read-only（get/list）と操作（create/patch/update）は障害時の影響度が異なるため、**フェーズごとに API を分離**する運用（read-only のみ → 操作追加）が事実上のベストプラクティス |
| K5 | CRD へのアクセスは group/version/plural をハードコードしがち。宣言でメソッドを生成すると typo による 404 を減らせる |

本 gem はこれらを**規約として標準化**し、(a) 新規 Rails アプリが 5 行程度の設定で
K8s CRD を扱えるようにし、(b) 実際の consumer アプリをこの gem に移行して両方向で検証する。

## 2. スコープ

### 2.1 本設計で扱うもの

- gem `k8s-rails` のアーキテクチャ・公開 API の設計
- 依存ポリシー（kruby pin、ActiveSupport の扱い）
- 例外体系・障害時の挙動定義
- テスト戦略（スタブによるユニットテスト、クラスタ不要）
- v0.1 / v0.2 のリリース境界
- consumer アプリへの移行手順（v0.1 検証の受け皿）

### 2.2 非スコープ（本設計の外）

- **core v1 リソースの CustomObjects 経路でのアクセス** — 2026-09-22 に**解消済み**（unified REST transport 導入、§5.2 改訂）。以前は core v1（Pod / Service / ConfigMap / Node 等）が `/api/v1/...`（group 区間なし）のため `CustomObjectsApi` では扱えず、`group: ""` 宣言は 404 になった。**named-group の built-in（apps/v1 の Deployment 等）は CustomObjects 経路でも動作していた**（generic な `/apis/{group}/...` クライアントのため）。現在の transport は `Kubernetes::ApiClient#call_api` 上の統一 REST 層で、core v1（`group: ""` → `/api/v1/...`）・named built-in・CRD を 1 つの経路で扱う
- **watch（ストリーム）** — v0.1 では非対応。kruby の watch は get/list より成熟度が低く、初版の API 保証範囲から外す（§10 で v0.5 対象）
- アプリの**デプロイ**（helm / kustomize 生成等） — `kuby-core` の領域
- RBAC 権限の付与・管理 — 呼び出しアプリ側の ClusterRole/Role の責務
- 複数クラスタ同時接続 — v0.1 は単一クラスタ前提（§11 展望）

### 2.3 前提

| # | 前提 |
|---|------|
| P1 | 実行環境は Kubernetes 1.27 以降を想定。API は 1.27〜1.31 系で動作確認 |
| P2 | クライアントは `kruby`（公式 OpenAPI クライアント系）。consumer アプリと同一の `~> 1.36.0` を基本 pin |
| P3 | 認証は (a) in-cluster ServiceAccount、(b) KUBECONFIG の 2 パターンのみを扱う。exec plugin / 他方式は v0.1 で保証しない |
| P4 | consumer アプリの K8s 利用（Argo Workflows / CronWorkflow 等の CRD）が、本 gem の移行検証の**最初かつ最低限のユースケース**である |

## 3. 全体構成

```
┌────────────────────────────────────────────────────┐
│ Rails アプリ（呼び出し側）                            │
│  K8sRails.configure { |c| c.namespace = "app" }   │
│  K8sRails.crd(group:, version:, plural:, kind:)   │
│                                                     │
│  MyApp::Workflow.list / .find / .create / .patch    │
└──────────────────────────┬─────────────────────────┘
                           │ 例外: K8sRails::Unavailable / ::NotFound / ::ApiError
┌──────────────────────────┴─────────────────────────┐
│ k8s-rails（本 gem）                                  │
│  ┌──────────────┐  ┌──────────────┐  ┌───────────┐ │
│  │ Config        │  │ Client       │  │ CRD       │ │
│  │ (initializer) │→ │ (接続解決+橋 │→ │ Resource  │ │
│  │               │  │ 渡し+計測)   │  │ (メソッド生成)│
│  └──────────────┘  └──────┬───────┘  └─────┬─────┘ │
│                           │                │        │
│  例外体系: Unavailable / NotFound / ApiError│        │
│  計測: ActiveSupport::Notifications (任意)    │        │
└──────────────────────────┴────────────────┼────────┘
                           │                │
┌──────────────────────────┴────────────────┴────────┐
│ kruby (~> 1.36.0) → Kubernetes API Server           │
│  (KUBECONFIG | ~/.kube/config | in-cluster SA token) │
│  ※kruby 1.36.x の探索順序は左→右（in-cluster は最後）  │
└────────────────────────────────────────────────────┘
```

データフローの原則:

- 呼び出しアプリは kruby に**直接触れない**（例外はテスト用注入のみ）。
  `K8sRails::Client` を挟むことで、kruby の API 変化・キー種別問題は gem 内部に封じ込める。
- クラスタ未接続でも gem のロード・設定は**副作用なし**で完了する（lazy connect）。
  接続は最初の API 呼び出し時（§5.2）。

## 4. ディレクトリ構成（gem 本体）

```
k8s-rails/
├── k8s-rails.gemspec
├── Gemfile                  # gemspec 参照 + 開発依存 (rspec, rubocop)
├── Rakefile
├── README.md
├── LICENSE                  # 既にある MIT（Dorian - Takahiro Ishida）
├── docs/
│   └── design.md            # 本設計書
├── lib/
│   ├── k8s-rails.rb         # エントリ。require 集 + モジュール定義
│   └── k8s_rails/
│       ├── version.rb       # VERSION = "0.4.0"
│       ├── configuration.rb # Config: namespace, connection, 計測 ON/OFF
│       ├── client.rb        # 接続解決・BearerToken 橋渡し・計測ラップ
│       ├── crd.rb           # K8sRails.crd 宣言 → Resource 生成
│       ├── resource.rb      # list/find/create/patch（生成先の基底クラス）
│       └── errors.rb        # Unavailable / NotFound / ApiError
├── spec/
│   ├── spec_helper.rb
│   ├── k8s_rails_spec.rb    # 設定 / lazy connect
│   ├── client_spec.rb       # 橋渡し・計測・例外変換
│   ├── crd_spec.rb          # 宣言 → メソッド生成
│   └── resource_spec.rb     # list/find/create/patch の整形
└── examples/
    └── rails-app/           # 最小 Rails 7.1 例（consumer 移行の雛形兼用）
```

## 5. 公開 API 設計

### 5.1 設定

```ruby
# config/initializers/k8s-rails.rb
K8sRails.configure do |config|
  config.namespace = ENV.fetch("K8S_NAMESPACE", "default")
  # HTTP タイムアウト（秒・#33）。既定 30。解決済み接続の `timeout` が kruby の
  # 未設定値 `0` のときのみ適用。`0` で無制限にオプトアウト
  # config.http_timeout = 30
  # 任意上書き（省略時は default_config の自動検出。kruby 1.36.x の探索順序は
  # KUBECONFIG → ~/.kube/config → in-cluster で、in-cluster が最後）
  # config.connection = Kubernetes::Configuration.default_config
  # config.instrumentation = true   # 既定 true（ActiveSupport 存在時のみ有効）
end
```

設定項目:

| キー | 既定 | 説明 |
|---|---|---|
| `namespace` | `"default"` | CRD 宣言が namespace 未指定時のデフォルト |
| `http_timeout` | `30` | HTTP タイムアウト（秒・#33）。接続解決時に、解決済み `Kubernetes::Configuration` の `timeout` が kruby の未設定値 `0` のときのみ適用（kruby 既定の `0` は libcurl 上**無制限待ち**で、Rails のリクエスト / ジョブを占有し得る）。`config.connection.timeout` に非 0 を明示した場合は**上書きしない**。`0` で kruby 既定の無制限にオプトアウト（kruby 側の `0` は「未設定」と区別できないため、オプトアウトは本キーで行う）。`nil` で組み込み既定値に戻す。非負 Integer / `nil` 以外は `ArgumentError`（`0.5` 等の Float は libcurl で `0`=無制限に丸められるため fail-fast）。`Resource` 操作と `connected?` の**双方**に同一適用（§5.2 の共通経路） |
| `connection` | `nil`（自動検出） | `Kubernetes::Configuration` インスタンス。認証を上書きする場合に指定。省略時の探索順序（kruby 1.36.x の loader 実装順）: **KUBECONFIG → `~/.kube/config` → in-cluster**（in-cluster はファイル系が両方無効な場合の**最後**。kruby 上げ替え時に loader を再確認すること — §7） |
| `api_client` | `nil` | **テスト専用**: kruby の `Kubernetes::ApiClient#call_api` と同型の 1 メソッド `call_api(http_method, path, opts)`（戻り値 `[data, status_code, headers]`。`http_method` は `:GET` / `:POST` / `:PATCH` / `:DELETE`、`path` は宣言の座標から構築された REST パス）を実装する素のオブジェクト。指定時は `Client.build` が接続解決をスキープして `StringKeyedAdapter` で包んで使う（§5.2・§9） |
| `instrumentation` | `true` | `ActiveSupport::Notifications` で計測する（§8） |

- 設定は `K8sRails.configure` で**一度だけ**。再実行は警告（`Warning`）+ 無視。
  **「一度だけ」はブロックが正常終了した場合に限る**: ブロックが異常終了した
  （任意の例外送出 — `LoadError` / `ScriptError` を含む — / `throw` /
  non-local return 等）場合は設定済みフラグがリセットされ、後続の `configure`
  は通常どおり実行される。ただし異常終了前に書き込まれた属性は共有 Configuration
  に**残存する**（部分的な設定状態になり得るため、再実行ブロックは依存する属性を
  全て設定する責務を負う。アトミックなロールバックは行わない — Configuration
  は純データで 5 属性のみのため、複写＋スワップの複雑さに見合わない）。
- `K8sRails.reset!`（テスト用）で接続キャッシュ・宣言済 CRD を破棄できる。

### 5.2 接続

```ruby
K8sRails::Client.build   # → 統一 REST transport（kruby ApiClient を包む。lazy。初回呼び出し時に接続）
K8sRails.connected?      # → 成功時は true。失敗は K8sRails::Unavailable / ApiError を raise
                          #   （false を返す経路なし）。/version 相当の軽量確認
                          #   （kruby 1.36.x の VersionApi#get_code（GET /version/）1 回）
                          #   `config.api_client` 注入時は I/O なしで true（§5.1 の
                          #   注入が接続面そのものだから。Resource 操作と整合させる）
```

`Client.build` が内部で行うこと（2026-09-22 に unified REST transport に改訂 —
旧実装は `CustomObjectsApi` 経由で CRD / named-group のみ、core v1 は 404）:

0. `config.api_client` があれば（テスト注入、§5.1）それを直接返し、以降の接続解決をスキップ
1. `config.connection` があればそれ、なければ `Kubernetes::Configuration.default_config`。**解決済み config は cached transport の寿命とともに memoize**（#31）— `connected?` はこの memoized config をプローブし、Resource 操作と同じ接続を検査する。暗黙の再解決はない。明示的な再読み込みは `reset!`（§5.1）のみ。解決に失敗した場合（kubeconfig 不正等）は memoize せず次回呼び出しで再試行。**解決と transport 生成は同一クリティカルセクション（`Client::BUILD_LOCK`）で行う**（#31 レビュー指摘: `||=` は非アトミック — スレッド環境で並行する初回操作と初回プローブが双方 `build_configuration` を実行し、後書き勝ちで再び接続不一致を起こし得る。ロック内で config を 1 回だけ解決し、transport 生成・K1 ブリッジ・probe 用 config 取得のすべてが同じ解決結果を共有する。`reset!` も同一ロックを取り reset と build の交錯を防ぐ。プローブの HTTP I/O はロック外）。**HTTP タイムアウト適用（#33）**: 解決済み接続の `timeout` が kruby の未設定値 `0` のとき、`config.http_timeout`（既定 30 秒）を適用する（明示設定は上書きしない。`http_timeout = 0` で無制限にオプトアウト — kruby 側の `0` は「未設定」と区別できないためオプトアウトは gem 側キーで行う。適用は冪等）。kruby は `config.timeout` を**リクエストごとに**読むため、解決後に利用者が直接 `config.connection.timeout` を変更しても以降のリクエストに反映される
2. **K1 橋渡し**: `api_key['authorization']` が `api_key['BearerToken']` に書かれていなければ複製し、その後の**全 `auth_settings` 呼び出し（= 全リクエスト）で再同期する**（kruby はリクエストごとに `auth_settings` を呼ぶ。in-cluster のトークン更新フックは `api_key_with_prefix("authorization")` 呼び出し時のみ発火するため、初回コピーに固定するとローテーション後のトークンがヘッダに到達せず長時間稼働プロセスで 401 が続く — #29 対応）。**スレッドセーフ**: リクエストが送出するトークンは当該呼び出しで新規取得した `authorization` 値を、その呼び出しの `auth_settings` 戻り値ハッシュに直接書き込むもので、共有 `api_key` への書き戻し後に再読みなし（並行リクエストの書き込みが挟んでも stale トークンを送出しない。共有キーは直接リーダ用の backing copy として更新を継続）。**app 側上書き**: ブリッジが最後に書いた値（`@k8s_rails_bridged_bearer_value` を追跡）と本次書き込み予定値のどちらも現 `BearerToken` と一致しない場合は、アプリが明示的に置き換えた（credential rotation）と判定し**同期を恒久的に停止** — app 側の値が権威となる（client 生成前の明示設定はブリッジ非設置、生成後の明示設定は同期停止で、いずれも上書きしない）
3. `Kubernetes::ApiClient` を生成し、`StringKeyedAdapter` で包む。**パス構築**: 宣言の座標から REST パスを構築して `call_api` で実行 — core v1（`group == ""`）は `/api/{version}[/namespaces/{ns}]/{plural}[/{name}]`、named（CRD・named built-in）は `/apis/{group}/{version}[/namespaces/{ns}]/{plural}[/{name}]`。`return_type: "Object"` で kruby が JSON をパース（symbol キー）したオブジェクトを返し、**文字列キー化**（K2）を API レスポンス後に行う（`K8sRails::Normalizer`、ActiveSupport 非依存）
4. **接続レベルの失敗**（DNS 失敗 / タイムアウト / 接続拒否等）は `K8sRails::Unavailable` に変換して `raise`（リトライはしない）。**kruby 1.36.x ではこれらの転送失敗は HTTP ステータスが無いため `Kubernetes::ApiError`（`code == 0`）として surfacing する**（§5.4 の変換表参照）。認可失敗（401/403）は §5.4 により `K8sRails::ApiError`

**対応リソース**: kruby が到達できる全リソースを 1 つの経路で扱う —
- core v1 built-in（Pod / Service / ConfigMap / Node 等）: `group: ""`
- named-group built-in（Deployment = `apps` / Ingress = `networking.k8s.io` 等）: 各 API group（**旧実装の `CustomObjectsApi` 経路でもこれらは `/apis/{group}/...` generic クライアントとして動作していた**）
- CRD: 各 CRD の group

`connected?` の解決順序:

0. `config.api_client` があれば（テスト注入、§5.1）**I/O なしで `true` を返す**。注入されたトランスポートが接続面そのもののため、実エンドポイントへのプローブは同一注入下の Resource 操作と矛盾する（#18 対応）。クラスタ到達性の真の確認が必要な場合は注入を解除した環境で行う
1. 以下 `Client.build` と同一だが、**解決済み config は memoize されたものを使用**（#31）— 既に client が構築済みなら再解決せず、Resource 操作と同一の接続・認証設定を `/version` プローブで検査する。未構築なら 1 回解決して memoize（以後の操作と共有）。`reset!` が明示的な再読み込み経路（#31）。解決失敗時（kubeconfig 不正等）は memoize せず次回再試行（§5.4 の ConfigError 変換は維持）。**解決と K1 橋渡しは `BUILD_LOCK` 内、プローブの HTTP I/O はロック外**で実行（#31 レビュー指摘: `||=` 非アトミック対策 — 並行する初回操作と初回プローブで解決が厳密に 1 回しか走らないことを決定論的回帰テストで担保）

### 5.3 リソース宣言（CRD / built-in 共通）

`K8sRails.crd` は core v1 built-in・named built-in・CRD の全てに同一の API（2026-09-22 の unified REST transport 導入で core v1 が有効化）:

```ruby
# config/initializers/k8s-rails_crd.rb（またはアプリケーションクラス内）
# core v1 built-in（group が空文字）
Pod = K8sRails.crd(
  group:  "",              # core v1（/api/v1 経路）
  version: "v1",
  plural: "pods",
  kind:   "Pod",
  namespace: K8sRails.config.namespace,   # 省略可
  readonly: false,                          # 既定 true。false で create/patch/delete 有効化（K4）
)

# named-group built-in（apps/v1 の Deployment 等）も同形
Deployment = K8sRails.crd(group: "apps", version: "v1", plural: "deployments", kind: "Deployment")

# CRD（従来の形・不変）
Workflow = K8sRails.crd(
  group:  "argoproj.io",
  version: "v1alpha1",
  plural: "workflows",
  kind:   "Workflow",
  namespace: K8sRails.config.namespace,   # 省略可
  readonly: false,                          # 既定 true。false で create/patch/delete 有効化（K4）
)

# cluster-scoped（ClusterIssuer / Node / ClusterWorkflowTemplate 等）は
# scope: :cluster を付け、namespace: は省略する（併用は ArgumentError）
ClusterIssuer = K8sRails.crd(
  group:  "cert-manager.io",
  version: "v1",
  plural: "clusterissuers",
  kind:   "ClusterIssuer",
  scope: :cluster,
)
```

宣言で生成されるメソッド（全て class メソッド。namespaced 系は任意の `namespace:` 引数を受け取り、宣言時のデフォルト namespace を上書き可能）:

| メソッド | 引数 | 戻り値 | readonly 制限 |
|---|---|---|---|
| `list` | `{}` | `[{"name" => "...", "labels" => {}, "spec" => {}, "status" => {}}, ...]`（**文字列キー**） | 常に有効 |
| `find(name)` | 必須 | 同型 or `K8sRails::NotFound`（raise） | 常に有効 |
| `create(attributes)` | body hash | 作成済みオブジェクト（文字列キー） | `readonly: false` のみ |
| `patch(name, operations)` | JSON Patch 操作配列 | 更新済みオブジェクト | `readonly: false` のみ |
| `delete(name)` | 必須 | API が返した削除結果をそのまま文字列キー化した Hash（即時削除なら Status オブジェクト、graceful な削除ではオブジェクト本体。下記の戻り値契約参照） | `readonly: false` のみ |
| `list_cluster` | `{}` | 同上（クラスタ横断。`namespace:` なし） | 常に有効 |
| `find_cluster(name)` | 必須 | 同上 or `K8sRails::NotFound` | 常に有効 |
| `create_cluster(attributes)` | body hash | 作成済みオブジェクト | `readonly: false` のみ |
| `patch_cluster(name, operations)` | JSON Patch 操作配列 | 更新済みオブジェクト | `readonly: false` のみ |
| `delete_cluster(name)` | 必須 | API が返した削除結果をそのまま文字列キー化した Hash（`delete` と同契約。下記参照） | `readonly: false` のみ |

スコープの契約（#17 対応）:

- `scope: :namespaced`（既定）の宣言では `*_cluster` メソッドは `ArgumentError`（CRD が namespaced のためクラスタ endpoint を呼んでも 404 になるだけ）。
- `scope: :cluster` の宣言では素の `list` / `find` / `create` / `patch` は `ArgumentError`（namespaced endpoint を呼ぶと 404 になるだけ。`namespace:` 引数は意味を持たない）。
- 宣言時に `scope: :cluster` と `namespace:` を併用した場合は `ArgumentError`（設定ミスの fail fast）。
- transport は kruby の `ApiClient#call_api` 上の統一 REST 層で、namespaced / cluster の区別はパス構築（`/namespaces/{ns}` の有無）のみ。テスト注入スタブは `call_api` の 1 メソッドを実装する（§9）。

対象名検証（#28 対応）:

- `find` / `patch` / `delete`（cluster 版を含む）は**通信前に**無効な対象名を拒否する: `nil` / 空文字列 / `.` / `..` → `ArgumentError`。`nil` 名はパス構築上コレクション URL になり、その DELETE は Delete Collection 呼び出し（一括削除リスク）になるため、fail fast する。`.` / `..` は HTTP クライアントのパス正規化で送信先が変わる（実測で確認）。
- ゲート順: スコープゲート → readonly ゲート → 対象名検証。全ゲートは計測（§8）より前に発火するため、拒否された操作は計測対象にならない。

- **戻り値は常に文字列キーの Hash**（K2 の規約を API 契約として固定）。
  `find` は存在しない場合 `K8sRails::NotFound` を raise（consumer アプリ側が `return nil` にしていたのは
  呼び出し側の都合。gem としては例外が明示的）。「存在しない場合は nil」が欲しい場合は
  `find_or_nil(name)` を併設する。
- `delete` / `delete_cluster` の戻り値は**API が返した削除結果をそのまま文字列キー化した Hash** で、
  固定形（Status）への変換はしない（#35）: 即時削除のリソース（実測: ConfigMap）では Status オブジェクト
  （`{"kind" => "Status", "status" => "Success", ...}`）、graceful な削除（grace period や finalizer の遅延。
  実測: Pod）ではオブジェクト本体（`metadata.deletionTimestamp` 付き）が返る。削除の**受付**と対象リソースの
  **完全消滅**は別物で、後者は `find_or_nil(name)` で確認する。
- `plural` / `kind` は自動推測しない（`workflows` / `Workflow` 等、推測が外れる CRD が多い）。
  宣言で必ず指定する（K5）。
- 同名 CRD の再宣言は `K8sRails::RedeclarationError`（設定ミス検出）。

### 5.4 例外体系（K3）

```ruby
K8sRails::Error < StandardError
├── K8sRails::Unavailable   # 接続不能・タイムアウト・DNS 失敗・kubeconfig 読み込み失敗等（クラスタ / 接続設定起因）
├── K8sRails::NotFound      # リソース不在（HTTP 404）
├── K8sRails::ApiError      # その他の API エラー（401/403/409/422 等）。#code と #response を保持
├── K8sRails::ReadOnlyError      # readonly: true 宣言で create/patch/delete が呼ばれた（設定ミス）
└── K8sRails::RedeclarationError # 同名 CRD の再宣言（設定ミス）
```

変換規則:

| kruby 側 | → gem 側 |
|---|---|
| kruby 転送層例外（DNS 失敗 / タイムアウト / 接続拒否等。kruby 1.36.x では **`ApiError`（`code == 0`）** として surfacing） | `Unavailable` |
| `Kubernetes::ConfigError`（kubeconfig 読み込み / context 解決の失敗。**設定読み込み時** = `Client.build` / `connected?` の設定解決段階、**通信時** = adapter / probe の双方で発生し得る） | `Unavailable`（元例外を `cause` に保持 — 設定解決段階では raw `ConfigError` を公開しない） |
| その他の `StandardError`（プログラミング/設定ミス、例: `NoMethodError`） | そのまま伝播（変換せず隠さない） |
| `Kubernetes::ApiError` code 404 | `NotFound` |
| `Kubernetes::ApiError` その他 | `ApiError`（code / response body を保持） |
| 宣言時に `readonly: true` で create/patch/delete を呼ばれた | `K8sRails::ReadOnlyError`（**設定ミス**なので raise せずには済ませない） |

呼び出しアプリ（Rails）側の推奨パターン:

```ruby
begin
  workflows = Workflow.list
rescue K8sRails::Unavailable => e
  render "k8s_unavailable"        # consumer アプリの「K8s 未接続」バナー相当
rescue K8sRails::NotFound
  redirect_to root_path, alert: "Workflow が見つかりません"
end
```

## 6. 依存ポリシー

| 依存 | 制約 | 理由 |
|---|---|---|
| Ruby | `>= 3.3, < 4.1`（`!= 4.1.0.preview1` で preview を除外） | 下限: kruby 1.36.x が `required_ruby_version ">= 3.3"` を宣言（RubyGems API で実測 2026-10-18、1.36.0.1〜1.36.5.2 全バージョン・1.36.5.3 は API v2 で 2026-12-04 実測）。上限: 「宣言した minor を必ず CI で検証する」方針 — 2026-09-22 に Ruby 4.0.7（stable）と Ruby 3.5.0-preview1（3.5 系で公開済みの唯一のリリース）で全 suite / rubocop を実行し緑を確認（matrix に 4.0.7 / 3.5.0-preview1 追加・v0.2.1）。kruby 1.36.5.2（2026-10-17 公開）でも 3.3.8 / 3.5.0-preview1 / 4.0.7 を再実測（#41）。1.36.5.3（2026-12-04 公開・kruby 側 security みのリリース — 開発依存 `addressable` バンプはテスト専用 `webmock` 経由のみで到達しランタイム経路に影響なし）でも再実測（v0.4.1）。**Ruby 4.1.0-preview1（2026-10-17 公開）は `!= 4.1.0.preview1` で区間から除外**（PR #42 レビュー指摘・Gem::Requirement の conjunctive `!=` で単一バージョン除外が可能 — 集合和は不要。実測: 4.1.0.preview1 = 不許可 / 4.0.7・3.5.0.preview1 = 許可 / 4.1 = 不許可。Gem.ruby_version は preview でも prerelease 形式 `4.1.0.preview1` を報告するため `< 4.1` 単独では除外されない実測）。matrix に追加できない理由: preview1 環境で `bundle install` が RubyGems/Bundler 既知の `uninitialized constant Pathname::SEPARATOR_PAT`（Bundler 4.0.23 でも再現）で失敗・ローカル実測 2026-10-17。rubygems の修正後または 4.1 stable リリース時に除外を外して matrix 追加。**注意: `!=` は 1 バージョンのみ除外** — 将来の preview（4.1.0.preview2 等）は再び区間内に現れるためその都度 `!=` を追加するか 4.1 stable 時に上限を `< 4.2` に上げる。3.5 stable / 4.1 stable がリリースされたら matrix を追加して検証（§10 / §13） |
| `kruby` | `~> 1.36.0` | consumer アプリと同一 pin。`~> 1.36.0` は 1.36.x のみ許可（`~> 1.36` 形式は 1.37 以降も許容してしまうため使用しない）。新しめの kruby に対応する場合は §7 の確認事項（client.rb の `call_api` 依存箇所・K1 橋渡し・`default_config` 探索順序）を済ませてから明示的に上げ替える |
| `activesupport` | **任意**（`>= 7.0`） | `defined?(ActiveSupport::Notifications)` でガード（計測のみ、§8）。Rails 無し環境（Cron スクリプト等）でも動作する必要がある — レスポンスの文字列キー化（K2）はこれに依存せず、gem 内部の純 Ruby 変換で担う（§5.2） |
| `rspec` / `rubocop` | 開発依存 | spec / lint |

- kruby への依存は **`K8sRails::Client` に閉じ込める**（§7）。
  kruby 上げ替え時の修正箇所を 1 ファイルに限定し、CHANGELOG に「対応 kruby」を明記する。

## 7. 実装規約（kruby 変化への耐性）

- `lib/k8s_rails/client.rb` **のみ**が `require "kubernetes"` してよい。
  他のファイルは kruby 定数・クラスを参照しない。
- kruby の API 呼び出しは `client.rb` 内の `Kubernetes::ApiClient#call_api`
  1 メソッドに集約する（unified REST transport。パスは `build_path` が宣言の
  座標から構築 — core v1 は `/api/{version}...`、named は `/apis/{group}/{version}...`）。
  `resource.rb` は
  `K8sRails.client.get(group, version, ns, plural, name)` のような **gem 内部 API** だけを使う。
- kruby 上げ替え時の作業は (1) `ApiClient#call_api` のシグネチャ・`opts` 形式（header_params /
  query_params / body / auth_names / return_type）の確認、(2) K1 橋渡しの要否と機構の確認
  （kruby 1.36.x 依存の事実: `auth_settings` が `BearerToken` を読む・in-cluster の更新フックが
  `api_key_with_prefix("authorization")` 呼び出し時のみ発火する — #29 のブリッジは `auth_settings`
  呼び出しごとに同期する設計のため、両事実が崩れた場合は再設計）、
  (3) **`Kubernetes::Configuration.default_config` の探索順序確認**
  （kruby 1.36.x の loader 実装順は **KUBECONFIG → `~/.kube/config` → in-cluster** で in-cluster が
  最後。README / 設計書 / 設定コメントがこの順序を明記しているため、loader が変わった場合は
  全箇所を同期する — #19 対応）に収まることをテスト（§9）で担保する。

## 8. 計測（ActiveSupport 任意）

`instrumentation: true` かつ ActiveSupport 存在時、各 API 呼び出しを計測する:

```
k8s-rails.request  payload: { operation: :list, group:, version:, plural:, namespace:
                               # operation は symbol（:list / :find / :create / :patch / :delete）
                               duration_ms:  # float（ミリ秒・小数点 2 桁）
                               status: "ok" | "unavailable" | "api_error" }
```

- `status` は **文字列**（`"ok"` / `"unavailable"` / `"api_error"`）、
  `operation` は **symbol**。例外は notification を発した上で **そのまま raise**
  される（計測は swallow しない）。

- **API 処理は `ActiveSupport::Notifications.instrument` のブロック内で実行される**（#32）。
  標準の開始・終了時刻が実処理を挟むため、標準の
  `ActiveSupport::Notifications::Event#duration` が実処理時間を反映する（旧実装は
  実処理の後にブロックなしで発行していたため標準 duration はほぼ 0 だった）。購読者が
  受信するのは finish イベント（裸名 `k8s-rails.request` を購読した場合、1 呼び出しに
  つき 1 イベント — AS 8.1.3.1 実測）で、`status` / `duration_ms` はブロックの
  `ensure` 内で設定されるため finish イベントの payload に常に含まれる。
  失敗時は `status` に加えて ActiveSupport 標準の `exception`
  （`[クラス名, メッセージ]`）と `exception_object`（例外オブジェクト・再送出される
  元例外と同一）が payload に付与される。K8sRails 例外階層外の例外
  （プログラミングエラー等）も `status` フォールバック `"api_error"` と標準メタデータの
  両方が付く。

- Rails アプリではこの notification を `ActiveSupport::Notifications` /
  `log_subscription` で拾える（ログ・ダッシュボード表示）。
- ActiveSupport 無い環境（または `instrumentation: false`）では no-op。
  この場合も **ブロックの戻り値はそのまま返る**（`nil` にはならない）。

## 9. テスト戦略（クラスタ不要）

| レイヤー | 手法 | 対象 |
|---|---|---|
| ユニット | `K8sRails.config.api_client` に**スタブ**（kruby `ApiClient#call_api` と同型の 1 メソッド `call_api(http_method, path, opts)` を実装する素のオブジェクト。`http_method` は `:GET` / `:POST` / `:PATCH` / `:DELETE`、`path` は宣言座標から構築された REST パス（core v1 `/api/v1/...` / named `/apis/{group}/{version}/...`）、戻り値 `[data, status_code, headers]`。`StringKeyedAdapter` がこの形式を呼ぶ）を注入 | client（橋渡し・例外変換・パス構築）、resource（整形・readonly 制限・スコープ制限）、crd（メソッド生成・scope 検証） |
| 設定 | spec 間で `K8sRails.reset!` | 宣言の破棄・再接続 |
| 実トランスポートのループバック層（#34） | **実際の kruby `ApiClient`**（typhoeus / libcurl パイプライン）をループバック HTTP サーバに対して駆動（`spec/support/recording_http_server.rb`）。接続録画（method / path / Content-Type / Authorization / body）とカナリアレスポンスで、配線そのもの（URL・メソッド・Content-Type・認証ヘッダー・デシリアライズ・K3 変換・kubeconfig ファイル解決・有限 timeout・接続拒否 / 切断 → `Unavailable`）を固定する。スタブ層だけでは #28〜#32 の不具合を検出できなかった（URL 正規化と認証ヘッダー生成を通らないため） | 実配線契約・エラー変換・設定解決・タイムアウト境界 |
| kind E2E（#34） | 隔離 kind クラスタで実クラスタ経路を検証（`scripts/e2e_kind.rb` + `rake e2e`）。ガード: 対象 context（current-context または `E2E_KIND_CONTEXT`）が `kind-*` でなければ**実行を拒否**。context 名の接尾辞でローカル kind クラスタを選択し、`kind get kubeconfig` の出力を private スナップショットに保存して `KUBECONFIG` に固定。利用者 kubeconfig の接続先や並行変更には依存しない。接続・cluster 読み取り・namespaced CRUD（patch は read-back で線上一致を検証・即時削除 = Status / Pod は**スケジューリング後**に graceful 削除 = オブジェクト本体 + 正の `metadata.deletionGracePeriodSeconds`）・後処理アサーション（全テストオブジェクトを exit 時に消去・DELETE 受諾ではなく**完全消滅**を有界ポーリングで確認・クレンジング失敗/消滅待ち超過は実行を失敗させる）+ オブジェクト名に run ごとのランダムサフィックス（同一クラスタでの並行実行の名称衝突回避） | 実クラスタ経路の統合検証 |

- CI は 2 ジョブで役割を分離する（#34）: `rspec-rubocop` マトリクス（宣言 Ruby
  全系統・クラスタ不要）と `e2e-kind` ジョブ（開発バージョン 1 系統 +
  helm/kind-action による隔離 kind クラスタ）。実クラスタへの常時接続 CI は
  ネットワーク依存のため採用しない（kind はジョブ内で完結する）。

## 10. リリース計画

| バージョン | 内容 | 出口基準 |
|---|---|---|
| **v0.1** | §5 の公開 API（CRD 宣言 / list / find / create / patch / 例外 / 計測 / スタブテスト）+ README | rspec 全緑 + **consumer アプリの K8s サービスを `k8s-rails` に移行して動作確認**（§12） |
| **v0.2** | #16–#19 の公開 API 拡充・修正（cluster-scoped CRD `scope:` + `*_cluster` メソッド、`configure` のアトミック契約、`connected?` の注入契約、kruby loader 探索順序の修正）。設計書 v0.1.12（案） | rspec 全緑（クラスタ不要）+ 公開 gem push（v0.1.0 と同導線） |
| **v0.3** | unified REST transport（`ApiClient#call_api` 上の統一 REST 層）で**対応リソースを全リソース（core v1 built-in 含）に拡大**＋`delete` / `delete_cluster` 追加（CRUD 完成）＋README QuickStart 改稿（Pod / Deployment CRUD を主例）。設計書 v0.1.15（案） | rspec 全緑（クラスタ不要）＋実クラスタ E2E（Pod / Deployment / Node 読み取り・ConfigMap create/patch/delete・readonly ゲート）＋公開 gem push（v0.1.0 と同導線） |
| **v0.4** | post-v0.3 バッチ: #28（対象名検証による一括削除防止 — `find` / `patch` / `delete`（cluster 版を含む）が `nil` / 空文字列 / `.` / `..` を通信前に `ArgumentError` で拒否）、#29（K1 ブリッジを全リクエストで再同期 — in-cluster ServiceAccount トークンローテーション反映・app の明示設定は上書きしない）、#30（kubeconfig 読み込み失敗を `Unavailable` に統一 — 元例外を `cause` 保持）、#31（`connected?` が Resource 操作と同一キャッシュ接続を検査・初回解決 + K1 ブリッジ + transport 生成を直列化）、#32（通知を ActiveSupport ブロック形式に移行 — 標準 `exception` / 実処理時間）、#33（**既定 HTTP タイムアウト 30 秒 — 挙動変更**。明示値は保持・`http_timeout = 0` でオプトアウト）、#41（kruby 1.36.5.2 実測検証・Ruby 4.1.0-preview1 を宣言範囲から `!=` で除外）。設計書 v0.1.23（案） | rspec 全緑（クラスタ不要）＋README 実行例の実クラスタ検証（#33・#41）＋公開 gem push（v0.1.0 と同導線） |
| v0.5 | watch（`watch` メソッド、kruby の watch サポート上）、kind E2E の CI 化、Ruby 3.5 stable / 4.1 stable の matrix 追加（stable リリースされたら検証の上追加。Ruby 3.5 preview / 4.0 は v0.2.1 で対応済み。4.1.0-preview1 はツールチェーン不具合（Bundler `Pathname::SEPARATOR_PAT`）で保留・宣言範囲から `!=` 除外済み — #41）、リトライポリシー | v0.4 運用のフィードバック |
| v0.6 | （展望）複数クラスタ（ネームスペース化された client 集合） | — |

v0.1 の milestone 分割（開発セッション向けのタスク単位目安）:

1. M0 — gem 骨子: gemspec / Gemfile / Rakefile / version / require 構造（rspec が回せる状態）
2. M1 — Configuration + reset!（K1 橋渡しを含む Client 実装、例外変換）
3. M2 — CRD 宣言 DSL + Resource（list / find / find_or_nil / create / patch、readonly 制限）
4. M3 — 計測 + README + rubocop 設定
5. M4 — consumer アプリへの移行と検証（§12）

## 11. 展望・検討事項（v0.1 では確定しない）

- **watch**: kruby の watch はストリーム処理であり、Rails のリクエスト応答型には不向き。
  導入するなら「watch 開始 → メッセージをキュー / NotificationCenter 相当に流す」の
  形で、ポーリング置き換えのユースケース（consumer アプリの 30 秒ポーリング等）から設計する。
- **複数クラスタ**: `K8sRails.cluster("prod") { ... }` のような名前付き client 集合。
  現時点で需要がないため v0.1 では単一クラスタ。
- **retries / timeout**: **timeout は実装済み（#33）** — kruby 1.36.x 既定の
  `timeout = 0`（libcurl 上**無制限待ち**）に対し、gem は接続解決時に
  `config.http_timeout`（既定 30 秒）を未設定のときのみ適用し、明示設定は
  上書きしない（§5.1 / §5.2 / README）。
  **リトライ**: gem 独自のバックオフは持たない（Rails 側の middleware /
  sidekiq retry で吸収するのが慣習）。kruby の `retry_configuration`
  （`max_retries > 0` で 429 / 5xx を指数バックオフで再試行）は利用者側の
  表面で、README に**総待ち時間が `max_retries` に依存する**点を含めて説明
  済み（タイムアウト自体は kruby 実装上リトライ対象外 — `retry_request?` は
  `timed_out?` で即 false）。
- **OpenTelemetry**: `instrumentation` を notification 経由にしているため、
  OTel instrumentation を別途足せる状態に留める（v0.1 で実装しない）。

## 12. consumer アプリへの移行（v0.1 検証）

実際の consumer Rails アプリの K8s サービス（kruby 直接利用）を `k8s-rails` に置き換えて動作を確認する:

1. `Gemfile` に `gem "k8s-rails", path: "../k8s-rails"`（開発期間限定。公開後は registry 版）
2. initializer に CRD 宣言（Argo Workflows / CronWorkflow 等の該当 CRD、
   `readonly: false`（操作系があるため））
3. K8s サービス内の kruby 呼び出しを `K8sRails` 経由に置換。**整形メソッド
   （summary 系）は consumer アプリ側に残す**
   （アプリ固有の表示ロジックのため、gem には載せない）
4. 例外: consumer アプリの Unavailable 相当を `K8sRails::Unavailable` に alias/
   rescue 統一
5. 検証: consumer アプリのテスト + K8s 読取が KUBECONFIG 経由で
   従来通り表示されること（実クラスタへの手動確認）

移行後も K8s サービスを**整形ラッパーとして残す**（コントローラの呼び出し先を変えない、
PR の差分を最小化）。

## 13. 命名・公開

- **gem 名 / リポジトリ名: `k8s-rails`**（RubyGems で空きを確認済み 2026-09-21）。
  当初の名 `kuberails` は **push 時の類似名チェックで却下**された
  （RubyGems は名前のハイフンを無視して比較し、`kube-rails`（2015 年の旧 gem・
  取得済み）と正規化すると同一文字列になるため使用不可）。命名規則は
  **gem 名 = ハイフン**（`k8s-rails`）・**モジュール = CamelCase**（`K8sRails`）・
  **ファイル / ディレクトリ = snake_case**（`lib/k8s_rails/`。エントリのみ
  `lib/k8s-rails.rb` と require 名に合わせたハイフン）で統一する
- GitHub: `doridoridoriand/k8s-rails`（org `k8s-rails` は他者が使用済み。個人アカウント配下）
- 公開は v0.1 完成後、**ローカル PC から手動 `gem push`**（kruby と同様の運用方針・
  2026-09-21 確定）。CI による自動公開は行わない。
  - 手順（owner がローカル PC で実施）:
    1. `bundle exec rake`（spec + rubocop）が全緑であることを確認
    2. CHANGELOG.md の該当バージョン節を確定（「Unreleased」のまま公開しない）
    3. `gem signin`（RubyGems アカウント・未作成なら先に作成）
    4. `gem build k8s-rails.gemspec` → `gem push k8s-rails-<VERSION>.gem`
  - 未取得の gem は**初回 push が所有権の取得**（`gem owner` は `--add` による
    **追加** owner のみで、位置引数に user を取る構文は存在しない・
    gem 4.0.7 `gem owner --help` で実測 2026-09-21）
  - 公開直前に tag を切って **remote へ push** すると追溯性が高い
    （`git tag v<VERSION> && git push origin v<VERSION>`）。
    GitHub 上でリリースコミットと tag が対応付けられ、
    公開した gem のバージョンがどのコミットに基づくかを追跡できる。
    tag 名と gemspec の `VERSION` は一致させる
  - テスト CI（`.github/workflows/test.yml`）は push / PR 時に rspec + rubocop を実行。
    gemspec の宣言範囲（`>= 3.3, < 4.1`）で公開済みの Ruby を matrix で検証:
    3.3.0（下限・kruby 1.36.x の `>= 3.3`）・3.3.8（開発）・
    3.4.10（3.4 系の最新 stable）・3.5.0-preview1（3.5 系の唯一の公開
    リリース・2026-09-22 にローカルで全 suite / rubocop 検証済み、
    kruby 1.36.5.2 で 2026-10-18・1.36.5.3 で 2026-12-04（v0.4.1）再検証）・
    4.0.7（4.0 系の最新 stable・2026-09-22 にローカルで全 suite /
    rubocop 検証済み、kruby 1.36.5.2 で 2026-10-18・1.36.5.3 で 2026-12-04（v0.4.1）再検証）。
    **Ruby 4.1.0-preview1**（2026-10-17 公開・ruby/ruby タグ実測）は
    `!= 4.1.0.preview1` で**宣言区間から除外**（#41・PR #42 レビュー指摘）:
    Gem.ruby_version は preview でも prerelease 形式（実測:
    4.1.0-preview1 → `4.1.0.preview1`）を報告するため `< 4.1` 単独では
    除外されない。conjunctive `!=` で名指し除外する（実測:
    4.1.0.preview1 = 不許可 / 4.0.7・3.5.0.preview1 = 許可 / 4.1 = 不許可）。
    matrix に追加できない理由: preview1 環境では `bundle install` が
    RubyGems/Bundler 既知の
    `uninitialized constant Pathname::SEPARATOR_PAT`（Bundler 4.0.23 でも
    再現・ローカル実測 2026-10-17）で失敗し、検証基盤が動かない。
    rubygems の修正後または 4.1 stable リリース時に除外を外して
    matrix へ追加する。`!=` は名指した 1 バージョンのみ除外するため、
    将来の preview（4.1.0.preview2 等）はその都度 `!=` を追加する。
    **宣言範囲を常に matrix がカバーする**こと（RubyGems の version
    requirement 配列は conjunctive（AND）で `!=` による単一バージョン除外が
    可能。集合和は不要。未検証 minor を区間で挟み込む形（`< 5.0` 等）は
    取らない — matrix 追加と範囲拡大をセットで行う。
    3.5 stable / 4.1 系等 stable 化された新リリースが出たら
    matrix への追加を忘れないこと）。
    テストはクラスタ不要（§9・スタブ注入 + 実トランスポートのループバック層）。
    kind E2E の CI 化は実装済み（#34・§9: `e2e-kind` ジョブ。rspec + rubocop
    マトリクスと役割分離）。
- `README` に「kruby pin」「対応 k8s バージョン（実測 v1.33.x で検証済み）」「K1 橋渡しの背景」
  を明記する（検索でヒットする重要な注意点のため）

## 14. 承認・変更履歴

| 版 | 日付 | 変更 | 承認 |
|---|---|---|---|
| 0.1 | 2026-09-15 | 初版（案）。実際の Rails アプリ実装の知見 K1–K5 を基に作成 | 未承認 |
| 0.1.1 | 2026-09-18 | PR #1 レビュー対応: 文字列キー化の純 Ruby 経路（ActiveSupport 非依存）、401/403→ApiError 統一、`throw`→`raise`、core v1 を built-in 扱いに修正、`~> 1.36.0` に統一、テスト注入の `api_client` 追加、例外ツリーに `ReadOnlyError`/`RedeclarationError` 追記、初期化子例を汎用化 | レビュー反映済み |
| 0.1.2 | 2026-09-18 | M1 実装にあたって kruby 1.36.2.1 を実機確認した差分を反映: `connected?` の endpoint を `VersionApi#get_code`（GET /version/）に修正、転送失敗（DNS/timeout/接続拒否）が `ApiError(code == 0)` として surfacing することを §5.2/§5.4 に明記、文字列キー化を常に `Normalizer`（`deep_stringify_keys` 経路廃止）に統一 | 実装反映済み |
| 0.1.3 | 2026-09-20 | M3 実装に伴う §8 の軽微明確化: notification の `operation` は symbol・`status` は文字列であること、例外は発火後そのまま raise（swallow しない）こと、no-op 時（AS 無 / instrumentation: false）もブロック値がそのまま返ること。加えて `connected?` の戻り値記述を実装に合わせ修正（false を返す経路なし・失敗は raise）、テストスタブのメソッド名を kruby `CustomObjectsApi` 形式（`*_namespaced_custom_object`）に修正 | 実装反映済み |
| 0.1.4 | 2026-09-21 | リリース準備（§13）: 公開導線を手動 `gem push` から**タグ基準の GitHub Actions**（`test.yml` / `publish.yml`）に更新、README に検証済み k8s サーババージョン（v1.33.x / microk8s v1.33.13）を追記、CHANGELOG.md を同梱、gemspec に `source_code_uri` / `changelog_uri` / `allowed_push_host` メタ情報を追加 | 実装反映済み |
| 0.1.5 | 2026-09-21 | PR #11 レビュー対応（Codex P2 + Copilot M/L 3 系統）: ①未取得 gem の owner 取得手順を「初回 push が所有権取得」に修正（`gem owner k8s-rails <user>` は無効構文・`gem owner --help` 実測、`--add` は追加のみ）・publish.yml / §13 ②テスト CI を Ruby 3.3.x matrix に（**`>= 3.2` は kruby 1.36.x の `>= 3.3` と非整合だったため、§6・gemspec・README の Ruby 下限を 3.3 に改訂**・RubyGems API で 1.36.x 全 7 バージョン実測）③tag 前の CHANGELOG 確定を手順化（publish workflow は CHANGELOG を書き換えないため） | 実装反映済み |
| 0.1.6 | 2026-09-21 | PR #11 レビュー第 2 波対応（Copilot ×2）: ①publish workflow に `verify` job（サポート Ruby 全バージョンの rake matrix）を追加し push job を `needs: verify` でゲート化（独立 Test workflow は tag 時に gem push をブロックできないため）・§13 ②テスト matrix の下限を 3.3.1 から **3.3.0** に（gemspec `>= 3.3` は 3.3.0 を含むため、宣言された最低バージョンを実際に検証） | 実装反映済み |
| 0.1.7 | 2026-09-21 | PR #11 レビュー第 3 波対応（Copilot ×1）: `>= 3.3` が Ruby 3.4+ も含むため、テスト / verify matrix に **3.4.10（最新 stable・ruby-lang.org 実測）** を追加（3.3.0 / 3.3.8 / 3.4.10 の 3 系統）。新しい stable minor が出た際の matrix 追加を §13 に手順として明記 | 実装反映済み |
| 0.1.8 | 2026-09-21 | PR #11 レビュー第 4 波対応（Copilot ×3）: 指摘（「Ruby 3.5 が stable 化したため matrix に追加せよ」）を検証した結果 **3.5 は preview であり claim は誤り**（ruby/ruby タグ `v3_5_0_preview1`・2026-09-21 実測）と判明。ただし指摘の根本（宣言と検証範囲のズレ）は**Ruby 4.0 が stable（v4.0.7）だったため**実際に存在した。対策として宣言範囲を **`>= 3.3, < 4.0` に改訂**（gemspec / §6 / README / CHANGELOG）し、宣言範囲 = matrix 検証範囲（3.3.0 / 3.3.8 / 3.4.10）を一致。4.0 / 3.5 対応は v0.2 以降で検証の上宣言に含める方針 | 実装反映済み |
| 0.1.9 | 2026-09-21 | public リポジトリ化の準備: ①公開導線を**ローカル PC から手動 `gem push`** に変更（kruby と同様の運用方針・CI 自動公開は廃止、publish workflow を削除、test workflow の push/PR テストのみ残す）②§13 公開手順の手動化（tag は追溯性のため推奨）③内部 consumer アプリの名称・構造への言及を §1〜§14 全箇所から除去し「consumer アプリ」に一般化 | 実装反映済み |
| 0.1.10 | 2026-09-21 | PR #12 レビュー対応（Copilot）: §13 の公開手順で tag の **remote への push**（`git push origin v<VERSION>`）が欠落しており、GitHub 上のリリースコミットとの対応付け（追溯性）が確保できないとの指摘を反映 | 実装反映済み |
| 0.1.11 | 2026-09-22 | Issue #16–#19 対応: ①#16 `configure` の例外送出時は設定済みフラグをリセット（「一度だけ」はブロック正常終了時にのみ成立）。例外前に書かれた属性は残存することを契約として明文化（§5.1）②#17 `scope: :namespaced`（既定）/ `:cluster` を宣言 API に追加。cluster 系 4 メソッド（`list_cluster` / `find_cluster` / `find_or_nil_cluster` / `create_cluster` / `patch_cluster`）と双方向の ArgumentError 契約（§5.3）。transport は kruby の `*_cluster_custom_object` 4 メソッドを新たに使用③#18 `connected?` は `config.api_client` 注入時に I/O なしで `true`（§5.2）。注入下で Resource 操作と接続確認の挙動を一致させる④#19 kruby 1.36.x の loader 実装順（**KUBECONFIG → `~/.kube/config` → in-cluster**）を README / 設計書 / 設定コメントに明記し、§7 の上げ替え確認事項に探索順序の再確認を追加（in-cluster は最後。従来の「in-cluster → KUBECONFIG」記述は誤り） | 実装反映済み |
| 0.1.12 | 2026-09-22 | PR #20 レビュー対応（Codex P2 + Copilot M/L 4 系統）: ①#16 のリセット範囲を `rescue StandardError` から**任意の異常終了**（`LoadError` / `ScriptError` / `throw` / non-local return 等）に拡大（成功マーカー + `ensure` で実装、spec 2 件追加）。§5.1 / README の契約文言も「任意の異常終了」に修正②README の「`namespace:` 引数を受け取る」記述を namespaced メソッドに限定（`*_cluster` は受け付けない）③§6 の kruby 上げ替え確認事項を 8 メソッド + 探索順序に同期④`api_client` 注入スタブの契約を namespaced 4 + cluster 4 の 8 メソッドに統一（§5.1 表 / configuration.rb コメント / §9） | 実装反映済み |
| 0.1.13 | 2026-09-22 | v0.2.1 リリース準備 — Ruby 対応範囲の拡大・検証: ①Ruby 4.0.7（stable・v4.0.7）上で全 rspec / rubocop を実行し動作確認（kruby 1.36.4.1 の install / 動作を含む）②宣言範囲を **`>= 3.3, < 4.1`** に拡大（gemspec / §6 / README / test.yml）。上限は「宣言した minor を必ず CI で検証する」方針で検証済みの 4.0 系に設定（`< 5.0` 等未検証 minor を区間で挟み込む形は RubyGems が集合和を表現できないため不採用・§13 に明記）③RubyGems は `3.5.0-preview1` を範囲内に満たすため 3.5 も実際に対応・検証（3.5.0-preview1 で全 suite / rubocop 緑確認）。matrix は 3.3.0 / 3.3.8 / 3.4.10 / 3.5.0-preview1 / 4.0.7 の 5 系統で範囲内公開済み Ruby を全カバー（§13） | 実装反映済み |
| 0.1.14 | 2026-09-22 | **対応リソースの拡大: unified REST transport 導入で core v1 built-in（Pod / Service / ConfigMap / Node 等）に対応**（旧 `CustomObjectsApi` 経路では `group: ""` が 404 だった唯一のギャップ。named built-in は従来から動作）。①transport を `Kubernetes::ApiClient#call_api` 上の統一 REST 層に改訂（`client.rb`。パス構築: core `/api/v1/...` / named `/apis/{group}/{version}/...`・CGI escape・json-patch Content-Type 維持）②`delete` / `delete_cluster` を追加（CRUD 完成。readonly ゲート同型。Status オブジェクトを文字列キーで返す）③テスト注入スタブの契約を `call_api` の 1 メソッドに統一（§5.1 表 / configuration.rb コメント / §9）④実クラスタ（v1.33.13）で Pod list / Deployment find / ConfigMap create・patch・delete / Node list_cluster を E2E 検証 | 実装反映済み |
| 0.1.15 | 2026-09-22 | v0.3.0 リリース準備: ①`VERSION` を 0.2.1 → **0.3.0**（version.rb + version spec）②CHANGELOG の `Unreleased` を **0.3.0** に確定③README の install pin（`~> 0.2` → `~> 0.3`）・`VERSION` 例・Roadmap 見出し（v0.3+ → v0.4+）を同期④§10 リリース計画表で v0.3 行を「実際にリリースした内容」に書き換え（unified REST transport / delete / README 改稿）、旧 v0.3 予定内容（watch / kind E2E / matrix 追加）を v0.4 へ、リトライポリシーを v0.4 へ、複数クラスタ展望を v0.5 へ移動⑤§2.2 / §9 / §13 の旧「v0.3 対象」参照を v0.4 に修正 | 実装反映済み |
| 0.1.16 | 2026-09-22 | v0.3.1 リリース準備: gemspec の `summary` / `description` 文言更新（PR #25）を**公開 gem として反映するための docs みのパッチリリース**。公開済み gem の文言は公開後に変更できない（RubyGems に gem メタの編集 API / UI なし）ため、0.3.1 の公開で RubyGems ページ表示が新文言に切り替わる。①`VERSION` を 0.3.0 → **0.3.1**（version.rb + version spec）②CHANGELOG に 0.3.1 セクション追加③README の `VERSION` 例・§3 ツリーコメントを同期。**コード・挙動の変更なし** | 実装反映済み |
| 0.1.17 | 2026-10-13 | Issue #28–#29 対応（両方 priority:high・v0.4 予定）: ①#28 `find` / `patch` / `delete`（cluster 版を含む）が無効な対象名（`nil` / 空文字列 / `.` / `..`）を**通信前に** `ArgumentError` で拒否（従来 `delete(nil)` は Delete Collection URL を生成し一括削除リスク、`.` / `..` は HTTP クライアントのパス正規化で送信先が変化。ゲート順は scope → readonly → 名検証・計測より前）。§5.3 / README に明記②#29 K1 ブリッジを「初回コピー」から「全 `auth_settings` 呼び出し（全リクエスト）で再同期」に改訂: kruby 1.36.x の in-cluster 更新フックは `api_key_with_prefix("authorization")` 呼び出し時のみ発火するため、初回コピー固定では ServiceAccount トークンローテーションが反映されず長時間稼働プロセスで 401 が続く問題を実修正。解決済み config の singleton class に sync モジュールを prepend。ユーザー明示設定の `BearerToken` はブリッジ・上書きしない（区別マーカー付き）。§5.2 / §7（上げ替えチェックリスト）/ README を同期③PR #36 レビュー対応: (a) 送出トークンを「共有 `api_key` 書き戻し後 `super` が再読みなし」に変更 — `super` が先に per-call settings を構築し、当該呼び出しで新規取得した `authorization` 値をその戻り値ハッシュに直接書き込む（スレッド環境で並行リクエストの stale 書き込みが挟んでも stale トークンを送出しない）(b) ブリッジが最後に書いた値を追跡（`@k8s_rails_bridged_bearer_value`）し、app が client 生成後に `BearerToken` を置き換えた場合は同期を恒久的に停止して app 側の値を権威とする（「上書きしない」保証を生成後の上書きまで拡張）| 実装反映済み |
| 0.1.18 | 2026-10-14 | Issue #32 対応: `k8s-rails.request` 通知を **ActiveSupport ブロック形式に移行**（API 処理を `ActiveSupport::Notifications.instrument` のブロック内で実行）。①標準 start/finish が実処理を挟み `Event#duration` が実処理時間を反映（旧実装は実処理後に発行し標準 duration はほぼ 0 だった）②失敗時に標準 `exception` / `exception_object` メタデータが付与（`status` / `duration_ms` はブロック `ensure` で設定され finish イベントに常に含まれる。元例外はそのまま再送出）③既存 payload 契約（operation / 座標 / duration_ms / status 列挙）・no-op・戻り値契約は不変。AS 8.1.3.1 実測: 裸名購読者は finish イベント 1 件のみ受信（§8）。※版数 0.1.17 は PR #36（#28/#29）が使用 | 実装反映済み |
| 0.1.19 | 2026-10-14 | Issue #30 対応: 接続設定の解決・クライアント生成段階（`Client.build` / `connected?` → `build_configuration`）での `Kubernetes::ConfigError` を `K8sRails::Unavailable` に**統一**（元例外を `cause` に保持 — rescue 内 raise の自動 cause。通信時の adapter / probe 変換と同一契約で、raw `ConfigError` は公開されない）。§5.4 変換規則表に ConfigError 行を追加・§5.4 例外ツリーの説明を同期・README 例外ツリーも同期。rescue は `ConfigError` のみの狭い形で、`NoMethodError` 等のプログラミングエラーは変換せず伝播。回帰テスト: 不正 context（kubeconfig の `current-context: missing`）で `Resource.list` / `connected?` の双方が `Unavailable` + `cause` = ConfigError | 実装反映済み |
| 0.1.20 | 2026-10-14 | Issue #31 対応: `connected?` が **Resource 操作と同じキャッシュ済み接続を検査**するように改訂 — 解決済み config を cached transport の寿命とともに memoize（`@resolved_connection_config`）し、`Client.build` と `connected?` の双方が同一解決結果を使用。旧実装は `connected?` が毎回 `build_configuration` を再解決し、設定解決結果が変わった場合にプローブは新しい接続 (B) を検査する一方 Resource 操作は旧接続 (A) を使い続ける不整合があった。暗黙の再解決はせず、明示的な再読み込み経路は `reset!`（§5.1）。解決失敗時は memoize せず次回再試行。§5.2（build 手順・connected? 解決順序）と README Connectivity check を同期。回帰テスト: `default_config` が接続 A → B の順で返す環境で (1) probe が A に対して発行されること（B 実測 0 リクエスト・2 つのローカル HTTP サーバで実測）、(2) `reset!` 後に B へ切り替わること。④PR #39 レビュー対応（Codex P2 + Copilot 同一指摘）: memoize（`||=`）は非アトミックで、スレッド環境で初回 Resource 操作と初回 `connected?` が並行すると双方が `build_configuration` を実行し後書き勝ちで再び接続不一致を起こし得る → `Client::BUILD_LOCK`（Mutex）を導入し、初回の config 解決・K1 橋渡し・transport 生成を同一クリティカルセクションに閉じた（プローブの HTTP I/O はロック外）。`reset!` も同一ロックで build との交錯を防ぐ。決定論的並行回帰テスト: 解決スタブが入口を観測できるよう待ち合わせし、(a) 解決呼び出しが厳密に 1 回（ロック待ちの 2 スレッド目は入口に入れない）(b) op/probe がともに接続 A へ発行（B 実測 0 リクエスト）を検証 — 修正前 lib でこの spec は失敗（revert-proof） | 実装反映済み |
| 0.1.21 | 2026-10-15 | Issue #33 対応: **既定の HTTP タイムアウト導入（挙動変更・#33）**。kruby 1.36.x の既定 `timeout = 0` は libcurl 上**無制限待ち**で、応答しない API が Rails のリクエスト / ジョブを占有し得る。`config.http_timeout`（既定 30 秒）を新設し、接続解決時に解決済み接続の `timeout` が未設定値 `0` のときのみ適用（明示設定は上書きしない。`http_timeout = 0` で無制限にオプトアウト — kruby 側 `0` は未設定と区別できないためオプトアウトは gem 側キーで行う。適用は冪等）。`Resource` 操作と `connected?` の双方に同一適用（§5.2 共通経路）。非負 Integer / `nil` 以外は `ArgumentError`（Float は libcurl で `0`=無制限に丸められるため fail-fast）。README に実行可能な設定例（kruby 読み込み含む）・kruby 既定 `0` = 無制限であること・kruby `retry_configuration` 使用時の総待ち時間が `max_retries` に依存する点（タイムアウト自体は kruby 実装上リトライ対象外）を追記。§11 の「retries / timeout」検討事項を実装済み方針に更新。実測: 3 秒遅延ループバックに対し `timeout = 1` で Resource 操作と `connected?` が双方 ~1.01 秒で `Unavailable`。※版数 0.1.20 はオープン PR #39（#31）が使用（並行 PR の事前割当規約） | 実装反映済み |
| 0.1.22 | 2026-10-18 | Issue #41 対応: kruby 1.36.5.2（2026-10-17 公開）への追従検証 — §6 pin（`~> 1.36.0`）は 1.36.5.2 を既に許容するため **pin 変更なし**。1.36.2.1 と 1.36.5.2 の gem lib 差分を実測で確認（version.rb の VERSION 文字列のみ・kruby CHANGELOG の記載と一致し OpenAPI・挙動契約は不変）→ §7 の 3 事実（call_api シグネチャ / K1 橋渡し事実 / loader 探索順序）は lib 同一のため機械的に成立。全 suite（132 examples / 0 failures・22 files no offenses）を Ruby 3.3.8 / 3.5.0-preview1 / 4.0.7 で再実測。kruby 1.36.5.2 の新ランタイム依存 `logger`（Ruby 4.0 での bundled gem 昇格対応）は transitive で解決・consumer 変更不要。matrix 未追加の理由（preview1 環境で `bundle install` が RubyGems/Bundler 既知の `uninitialized constant Pathname::SEPARATOR_PAT`（Bundler 4.0.23 でも再現）で失敗・ローカル rbenv 4.1.0-preview1 実測）は gemspec / README / §6・§13 / CI コメントに記録。**PR #42 レビュー指摘で修正**: 初版の「RubyGems は集合和を表現できないため除外不能」は誤り — `Gem::Requirement` の conjunctive `!=` で単一バージョン除外は可能（実測: 4.1.0.preview1 不許可 / 4.0.7・3.5.0.preview1 許可 / 4.1 不許可）で、gemspec を `">= 3.3"` / `"< 4.1"` / `"!= 4.1.0.preview1"` の 3 件の conjunctive requirement に改訂。Gem.ruby_version は preview でも prerelease 形式（`4.1.0.preview1`）を報告し `< 4.1` 単独では除外されない実測も追記。`!=` は 1 バージョンのみ除外のため将来の preview はその都度追加または 4.1 stable 時に上限 `< 4.2` へ。§6 / §10 / §13 / gemspec / README / CI コメント / CHANGELOG を同期 | 実装反映済み |
| 0.1.23 | 2026-10-19 | v0.4.0 リリース準備: ①`VERSION` を 0.3.1 → **0.4.0**（version.rb + version spec。#33 が既定タイムアウト導入という挙動変更を含むため minor バンプ — patch ではない）②CHANGELOG の `Unreleased`（#28–#33・#41 分）を **0.4.0** に確定（タグ時点で Unreleased バケットを残さない）③README の install pin（`~> 0.3` → `~> 0.4`）・`VERSION` 例・Roadmap 見出し（v0.4+ → v0.5+）同期と Ruby 4.1 stable 時の解除手順（`!=` 除外の削除・`< 4.2` 拡張・matrix 追加）追記④§10 リリース計画表で v0.4 行を「実際にリリースした内容」（#28–#33・#41）に書き換え、旧 v0.4 予定内容（watch / kind E2E CI 化 / matrix 追加 / リトライポリシー）を v0.5 へ、複数クラスタ展望を v0.6 へ移動⑤§2.2 / §9 / §13 / test.yml コメントの旧版参照を v0.5 に修正（test.yml コメントは v0.3 表記のまま残存していたため併せて修正） | 実装反映済み |
| 0.1.24 | 2026-11-07 | Issue #35 対応（docs のみ・コード変更なし）: `delete` / `delete_cluster` の戻り値を「**API が返した削除結果をそのまま文字列キー化した Hash**」に訂正（0.1.14 時点の Status 固定一般化を撤廃。実測: 即時削除 = Status オブジェクト `status: "Success"`、graceful な削除 = オブジェクト本体 + `metadata.deletionTimestamp` — K8s 1.36.1 実クラスタで ConfigMap / Pod の DELETE レスポンスを採取）+ 削除の**受付**と**完全消滅**の区別（`find_or_nil` で確認）を明記。§5.3 のメソッド表と戻り値契約の bullet、README（Pod 削除例 + 「What delete returns」節）、`Resource#delete` コメント、CHANGELOG（0.3.0 項の訂正 + Unreleased 追記）を同期。双方のレスポンス形状のパススルーを spec で担保 | 実装反映済み |
| 0.1.25 | 2026-11-07 | Issue #34 対応: ①**実トランスポートのループバック層**（§9 新層）: 実 kruby `ApiClient`（typhoeus / libcurl）をループバック HTTP サーバ（`spec/support/recording_http_server.rb`・accept 待ちの parked スレッド規約）に対して駆動し、配線そのもの（core / named × namespaced / cluster のパス・CGI escape の透過性・POST / PATCH の Content-Type + JSON body・クラスタコレクション `/api/v1/namespaces`・深い文字列キー化・実 404 → `NotFound` / 実 401・403・500 → `ApiError`・`KUBECONFIG` ファイル解決）を回帰テスト化。タイムアウト境界は #33 の slow-response spec（実トランスポート・実タイムアウト）が担保 ②通信障害境界: 接続拒否・接続切断（accept 後 close）→ `Unavailable` への変換を実トランスポートで固定 ③**kind E2E**: `scripts/e2e_kind.rb` + `rake e2e` — ガード（対象 context が `kind-*` 以外で拒否・context の接尾辞で指定したクラスタの接続情報を `kind get kubeconfig` から取得し private スナップショットに固定 — 利用者 kubeconfig の接続先や並行変更に依存しない）、接続・cluster 読み取り・namespaced CRUD（patch は read-back で線上一致を検証・即時削除 = Status / Pod はスケジューリング後に graceful 削除 = オブジェクト本体 + 正の `metadata.deletionGracePeriodSeconds`）・後処理アサーション（クレンジングはリソースごとに独立実行 + **完全消滅**の bounded ポーリング・失敗時は実行を失敗させる・オブジェクト名にランダムサフィックスで並行実行の衝突を回避） ④**CI**: `e2e-kind` ジョブ（helm/kind-action 公式導線・開発 Ruby 3.3.8 1 系統・rspec + rubocop マトリクスと役割分離）を test.yml に追加 ⑤README に検証層（ユニット / 実トランスポート・ループバック / kind E2E）と CI 役割を記載（EN）、Roadmap の kind E2E 項を実装済みに反映 ⑥§9・§13 を現状に同期。実測: ローカル kind クラスタで E2E 全項目合格 | 実装反映済み |
| 0.1.26 | 2026-12-04 | kruby 1.36.5.3（2026-12-04 公開）への追従検証 + v0.4.1 リリース準備 — §6 pin（`~> 1.36.0`）は 1.36.5.3 を既に許容するため **pin 変更なし**。1.36.5.2 と 1.36.5.3 の gem lib 差分を実測で確認（`lib/kubernetes/version.rb` の VERSION 文字列のみ・gemspec（required_ruby_version / ランタイム依存）も同一 — kruby CHANGELOG の記載と一致し OpenAPI・挙動契約は不変。kruby 側変更は開発依存 `addressable` バンプ（Dependabot 14 件・テスト専用 `webmock` 経由のみで到達しランタイム経路に影響なし）+ リリースメタ更新の security みリリース）→ §7 の 3 事実（call_api シグネチャ / K1 橋渡し事実 / loader 探索順序）は lib 同一のため機械的に成立。全 suite（154 examples / 0 failures・28 files no offenses）を Ruby 3.3.8 / 3.5.0-preview1 / 4.0.7 で再実測（3.5.0-preview1 は CI 同様の ffi source ビルド）。①`VERSION` を 0.4.0 → **0.4.1**（version.rb + version spec）②CHANGELOG の `Unreleased`（#35・#34 分）に 1.36.5.3 追従検証項を追加し **0.4.1** に確定③README の `VERSION` 例・対応表の再実測記録を同期④§6 / §13 / gemspec コメントの実測記録を同期。**コード・公開 API・挙動の変更なし**（0.4.0 以降にマージ済みの #35・#34 を公開 gem に届ける docs / 検証みのパッチリリース） | 実装反映済み |
