# Soba House 商用化前 全体監査レポート

- 監査日: 2026-12-03
- 対象リポジトリ: `sasassan/soba-ec-overseas`（コミット `3e3dd96`, ブランチ `main`）
- 対象本番環境: https://soba-ec-overseas.vercel.app（Vercel + Neon PostgreSQL）
- 監査方法: 全ソースコード精読（42ファイル）、本番サイトへの実HTTP疎通確認、ローカルDB内容確認、git履歴・環境変数・デプロイ設定確認
- 監査目的: 商用ECプラットフォームへの転換可否の判定と、問題点の重大度分類

---

## 1. 監査サマリー

| 重大度 | 件数 | 概要 |
| --- | --- | --- |
| Critical | 6 | 顧客PII無認証露出、セッション鍵フォールバック、ブルートフォース無対策、注文番号衝突、本番データ損失リスク、マイグレーション管理欠如 |
| High | 14 | 決済・カート・在庫・商品管理CRUD・画像・送料管理・メール・法的ページ・輸出コンプラ・顧客管理・監視・テスト・SEO・モード分離の未実装 |
| Medium | 9 | モバイルナビ、アクセシビリティ、注文一覧UX、制約欠如、エラーページ、データ二重管理 等 |
| Low | 5 | favicon、独自ドメイン、多言語方針 等 |

**結論**: 現状は「技術的にしっかり作られたデモ（MVP）」であり、商用化の土台としてのコード品質・セキュリティ意識は良好。ただし決済・在庫・商品管理・法的・輸出コンプライアンスなど商用必須機能が未実装のため、**現状のままでは商用化不可**。本レポートの問題点を解消する7フェーズ計画（`docs/implementation-plan.md`）で商用化可能。

---

## 2. 現行システム構成

### 2.1 技術スタック

| 項目 | 内容 |
| --- | --- |
| フレームワーク | Next.js 16.4.6（App Router / Turbopack / Server Actions / Route Handlers） |
| UI | React 19.3.0, Tailwind CSS 4.3.3（`@tailwindcss/turbopack` ローダー） |
| 言語 | TypeScript 5 |
| DB | 本番: PostgreSQL（`pg`）via Neon（Vercel Marketplace）/ ローカル: SQLite（`better-sqlite3`） |
| ホスティング | Vercel（projectId: `prj_Aay7X3EquuH4FOJtOdZVXhYZ27ot`） |
| 決済 / メール | **なし** |
| テスト / CI | **なし** |
| 依存パッケージ | `better-sqlite3`, `next`, `pg`, `react`, `react-dom`, `server-only` のみ |

### 2.2 ルーティング全量調査（動作確認済み）

**ストアフロント（英語）**

| ルート | 状態 | 内容 |
| --- | --- | --- |
| `/` | ✅ 正常 | トップページ（ヒーロー、3入口カード、商品誘導） |
| `/products` | ✅ 正常 | 商品一覧（8商品、グリッド表示） |
| `/products/[slug]` | ✅ 正常 | 商品詳細（味・内容量・重量・茹で時間・アレルゲン・冷/温の食べ方） |
| `/preferences` | ✅ 正常 | タグによる好み絞り込み |
| `/how-to-eat` | ✅ 正常 | 食べ方ガイド一覧 |
| `/how-to-eat/[slug]` | ✅ 正常 | 商品別の調理ガイド（QRコード想定の個別ページ） |
| `/seasonal-box` | ✅ 正常 | ボックスコンフィギュレータ（Tasting / Sharing 2種、重量・送料リアルタイム計算） |
| `/order/[id]` | ✅ 正常 | 注文確認ページ（テスト注文の結果表示） |

**管理画面（日本語）**

| ルート | 状態 | 内容 |
| --- | --- | --- |
| `/admin` | ✅ リダイレクト | `/admin/orders` へ |
| `/admin/login` | ✅ 正常 | パスワードログイン（ADMIN_PASSWORD 未設定時は無効化表示） |
| `/admin/orders` | ✅ 正常 | 注文一覧（ステータス変更フォーム付き） |
| `/admin/orders/[id]/packing` | ✅ 正常 | 箱詰め画面（宛先・商品・通関申告用内容品リスト） |
| `/admin/orders/[id]/packing-slip` | ✅ 正常 | 印刷用箱詰め指示書（`@media print` 対応、別タブ） |

**API**

| ルート | 状態 | 内容 |
| --- | --- | --- |
| `POST /api/orders` | ✅ 正常 | テスト注文作成。サーバー側で商品マスタ照合・数量検証・価格再計算。認証なし |
| `GET /api/orders` | ✅ 405 | メソッド未対応（正しい挙動） |

**本番疎通確認の実測結果**（2026-12-03）:
- `GET /` → 200、`GET /seasonal-box` → 200（コンフィギュレータ描画・価格計算確認）
- `GET /admin` → 307 → `/admin/login`（認証ガード正常動作）
- `POST /api/orders`（空items）→ 400 `{"error":"No items in the order."}`
- `POST /api/orders`（不正商品コード `NOPE-1`）→ 400 `{"error":"Unknown product code: NOPE-1"}`（価格改ざん・存在しない商品をサーバー側で拒否。良好）
- `GET /robots.txt` → 404、`GET /sitemap.xml` → 404（SEO基盤なし）

**リンク・ボタン・フォーム**: 未実装機能へのリンク、ダミーボタン、`href="#"` は検出されなかった。「Place Test Order」ボタンは仕様上のデモボタン（実注文を装わない点で適切）。

### 2.3 現行DBスキーマ

`schema.sql` / `src/lib/db-postgres.ts`（埋め込みDDL）/ `src/lib/db-sqlite.ts`（SQLite版）の3箇所に同内容のスキーマが存在。

| テーブル | 主要カラム | 備考 |
| --- | --- | --- |
| `products` | code(PK), slug(UNIQUE), name_en, name_ja, category, net_quantity, weight_grams, price_usd | 起動時にTSデータからseedされるが、**画面はTSを直接参照**（DB側は事実上未使用） |
| `seasonal_box_templates` | id(PK), name_en, name_ja, slots_json | 同様にseedのみ |
| `orders` | id(BIGSERIAL PK), order_number(UNIQUE), 顧客住所8項目, subtotal/shipping/total(NUMERIC(10,2)), total_weight_grams, status(DEFAULT 'unpacked'), created_at | 更新系: updated_atなし |
| `order_items` | id, order_id(FK CASCADE), product_code, 商品名・単価・数量・重量の**スナップショット** | インデックスあり。ロット・原価のスナップショットなし |

- 注文ステータス: `unpacked` → `packed` → `shipped`（TEXT、CHECK制約なし）
- ローカルSQLite実データ: 注文3件（packed 2 / unpacked 1）＝テスト注文のみ
- スナップショット方式（注文時点の商品名・価格・重量をコピー）自体は**正しい設計**。ただし原価・ロット・HSコードのスナップショットがないため、利益計算・追跡可能性に欠ける

### 2.4 ハードコード・仮データ一覧

| 場所 | 内容 |
| --- | --- |
| `src/data/products.ts` | 商品8点（乾麺6 + つゆ2）の全データ（名前・価格・重量・アレルゲン・食べ方等）。価格 $6.50–11.00、包装重量は推定値（`packagingWeightProvisional: true`） |
| `src/data/shipping-config.ts` | 送料テーブル（日本郵便国際エアパケット・米国向け 100g刻み $8.00–34.60）。為替 150円/USD 固定、`provisional: true` |
| `src/data/seasonal-box.ts` | ボックステンプレート2種（Tasting / Sharing） |
| `src/data/sample-address.ts` | テスト注文用サンプル住所（Jane Doe / San Francisco）＝フォーム初期値 |
| `src/lib/store-labels.ts` | 「Demo store — no real payments or shipments」表記 |
| 商品画像 | **一切なし**（全商品がテキストのみ。商用食品ECとして重大） |

---

## 3. セキュリティ監査

### 3.1 管理画面認証（`src/lib/auth.ts`, `src/lib/admin-password.ts`）

**現状の実装（良好な点）**:
- HMAC-SHA256署名Cookie（`soba_admin_session`）: `httpOnly` / 本番`secure` / `sameSite=lax` / 7日有効
- パスワード比較・Cookie比較に `timingSafeEqual`（タイミング攻撃対策）
- `ADMIN_PASSWORD` 未設定または `admin` のままの場合、管理機能全体（ログイン・過去セッション含む）を**自動無効化**（起動時警告付き）
- 全管理Server Actionsが `isAuthenticated()` でゲート（`src/app/admin/order-actions.ts`）
- `(protected)` レイアウトで全管理ページをガード

**弱点**:
1. セッション署名の対象が静的固定文字列 `"admin-session-v1"`。スタッフID・セッションID・発行時刻を含まないため、**個別のセッション無効化・失効制御が不可能**（パスワード変更後も既発行Cookieが7日間有効）
2. 署名鍵のフォールバック連鎖: `SESSION_SECRET` → `ADMIN_PASSWORD` → ハードコード値 `"soba-ec-dev-secret-change-me"`。**`SESSION_SECRET` 未設定かつ `ADMIN_PASSWORD` が弱い場合、Cookieが偽造可能**
3. ログイン試行のレート制限・アカウントロックなし（ブルートフォース対策なし）
4. 2FA（TOTP）なし
5. 単一パスワード共有方式（スタッフ個人ID・役割なし）
6. ログイン・操作の監査ログなし
7. セッション有効期限7日は運用上長い（要短縮・スライディング方式化の検討）

### 3.2 APIセキュリティ

- `POST /api/orders`: 認証なし（テスト注文用の設計）。**良い点**: クライアント送信の価格・商品名を信頼せず、サーバーで商品マスタ照合・価格再計算・数量上限（1–50）検証を実施
- **欠けている点**: レート制限なし、冪等性キーなし（二重送信防止はクライアントの `submitting` フラグのみ）、注文番号が `Math.random()` 4桁（`SOBA-YYYYMMDD-####`）で衝突時にUNIQUE制約違反→500エラー
- 入力バリデーションは手書き（zod等のスキーマライブラリなし）。現状は堅牢だが、拡張時に一貫性維持が難しい

### 3.3 CSRF / XSS / SQLi

| 項目 | 評価 | 根拠 |
| --- | --- | --- |
| CSRF | 低リスク（要留意） | Server Actions は Next.js 組み込みの Origin/Host 検証あり。`/api/orders` はCookie認証を使わないためCSRF対象外。**ただし将来のCookie認証API（カート等）にはCSRF/Origin検証が必須** |
| XSS | 低リスク | React自動エスケープ、`dangerouslySetInnerHTML` 不使用。管理画面のDB由来データもエスケープ済み |
| SQLi | 低リスク | 全クエリがプレースホルダ（`$1` / `@param`）でパラメータ化。文字列連結クエリなし |

### 3.4 環境変数・秘密情報管理

- `.env` / `.env.local` は `.gitignore` 対象であることを `git check-ignore` で確認済み（コミットされていない）
- `.env.example` はプレースホルダのみ（安全）
- 利用変数: `ADMIN_PASSWORD`, `SESSION_SECRET`, `DATABASE_URL`, `DATABASE_SSL`, `SQLITE_PATH`
- **要確認**: Vercel側の `ADMIN_PASSWORD` の強度・`SESSION_SECRET` 設定有無は外部から検証不可。デプロイ後に必ず確認すること

### 3.5 情報露出

- **Critical**: ストアフロントの注文確認ページ `/order/[id]` が**認証なし**で顧客の氏名・メールアドレス・住所を表示。`id` はBIGSERIAL連番のため、IDを順にアクセスすれば**全注文の顧客PIIを列挙可能**（現状はデモデータだが、実顧客データでは重大事故）
- 管理画面の packing / packing-slip は認証ガード済み（`(protected)` レイアウト）✅
- その他、リポジトリ内にAPIキー等の秘密情報のコミットなし（git履歴確認済み）

### 3.6 その他のセキュリティ事項

- セキュリティレスポンスヘッダ（CSP等）の明示設定なし
- `DATABASE_SSL` 時に `rejectUnauthorized: false`（証明書検証を緩和。サーバーレス環境では一般的だが、可能ならCA検証を推奨）
- Sentry等の監視・アラートなし、DBバックアップ方針の記述なし

---

## 4. データ・API監査

### 4.1 商品マスタの二重管理（要解消）

- 画面が参照するのは `src/data/products.ts` のハードコードデータであり、DBの `products` テーブルは起動時にseedされるだけで**読み取りに一切使われていない**
- 管理画面に商品CRUDがないため、価格変更・新商品追加にコード変更＋デプロイが必要（商用運用では致命的）
- 商用化では **DBを唯一の真実（single source of truth）** とし、TSデータは初期シードにのみ使用する構成へ移行する

### 4.2 注文データ

- スナップショット方式は正しいが、以下が不足:
  - 原価スナップショットなし → 注文別利益計算不可
  - 通貨固定USD、税率概念なし
  - `updated_at` なし（ステータス変更時刻の追跡不可）
  - 追跡番号・配送業者・決済状態・キャンセル理由のフィールドなし
- 注文番号採番: `Math.random()` 4桁は衝突時に注文が500で失敗する。連番 or UUIDベースへの移行が必要

### 4.3 送料

- ハードコードテーブル（`src/data/shipping-config.ts`）、為替150円/USD固定、`provisional: true`
- 管理画面から編集不可。商用化では `shipping_rates` テーブル化＋実勢レート連携が必要

---

## 5. UI/UX監査

### 5.1 レスポンシブ

- Tailwindグリッドで概ね対応（商品一覧 1→2→3カラム、管理テーブルは `overflow-x-auto`）
- **問題**: ヘッダーナビゲーションにハンバーガーメニューがなく、小画面（〜360px）で5項目が窮屈（Medium）

### 5.2 商品体験

- **High**: 商品画像が一切ない。食品ECでは致命的
- **High**: 商品詳細ページに「カートに追加」がない。単品購入不可で、購入導線はシーズナルボックス経由のみ
- 味覚チャート（レーダーチャート等）なし、関連商品なし、栄養成分表示なし

### 5.3 フォーム・エラーハンドリング

- サーバー側検証（`/api/orders`）は堅牢。クライアントは `required` 属性のみ（メール形式・郵便番号形式の検証なし）
- APIエラーはインライン表示され、送信中はボタン無効化（二重送信の基本対策あり）✅
- カスタム404/500エラーページなし（Medium）

### 5.4 アクセシビリティ（WCAG基本項目）

- セマンティックHTML（header/nav/main/footer/dl/table）は良好 ✅
- 問題点: `focus-visible` スタイル未定義、印刷ボタン等に可視ラベル不足、コントラストが低い箇所（`cream-dim` on `ink-soft` 等）、`html lang="en"` 固定（管理画面は日本語）、フォームのラベル関連付けは概ねOK
- 評価: WCAG 2.1 AA の一部項目（コントラスト、フォーカス可視化）を未達。商用化では要改善（Medium）

---

## 6. インフラ監査

### 6.1 デプロイ

- Vercel（ゼロコンフィグ、`vercel.json` なし）。Neon PostgreSQL は Vercel Marketplace 経由で接続済み
- ビルド: `next build`（Turbopack）。CI/CD・プレビューデプロイでのテスト実行なし
- 独自ドメイン未接続（`.vercel.app` のまま）

### 6.2 DB運用

- スキーマ適用方式: アプリ起動時に `CREATE TABLE IF NOT EXISTS` + seed を**毎回実行**（`ensureSchema()`）。マイグレーションバージョン管理なし、ロールバック手順なし。コールドスタート同時実行時の競合リスクあり
- スキーマが3箇所（`schema.sql` / `db-postgres.ts` / `db-sqlite.ts`）に重複しており、同期漏れリスク
- **Critical**: `DATABASE_URL` 未設定時は SQLite にフォールバックし、Vercel上では `/tmp/soba.db`（エフェメラル）に保存される。**環境変数が外れただけで注文データが無音で消える**設計。商用ではフォールバックの禁止 or 明示的な起動失敗が必要

---

## 7. 問題一覧（重大度別）

### Critical（商用化を阻むセキュリティ・データ整合性の問題）

| ID | 問題 | 場所 | 対策（対応フェーズ） |
| --- | --- | --- | --- |
| C1 | `/order/[id]` が認証なしで顧客PII（氏名・メール・住所）を表示。連番IDで全注文列挙可能 | `src/app/(storefront)/order/[id]/page.tsx` | オーダー番号+アクセストークン方式に変更（P2） |
| C2 | セッション署名鍵が `SESSION_SECRET`→`ADMIN_PASSWORD`→ハードコード値にフォールバック。弱いパスワードだとCookie偽造可能 | `src/lib/auth.ts:12-18` | `SESSION_SECRET` 必須化、スタッフID入りセッション（P1） |
| C3 | 管理ログインのレート制限・ブルートフォース対策なし | `src/app/admin/actions.ts` | IPベースレート制限＋ロックアウト（P1） |
| C4 | 注文番号が `Math.random()` 4桁で衝突時にUNIQUE違反→注文500失敗 | `src/lib/db-postgres.ts:171-175`, `db-sqlite.ts:136-140` | シーケンス/UUID採番＋リトライ（P2） |
| C5 | `DATABASE_URL` 未設定時、本番でSQLite `/tmp` にフォールバックし注文が無音で消える | `src/lib/db.ts:27`, `db-sqlite.ts:21` | 本番ではPostgres必須化（P1） |
| C6 | マイグレーション管理なし（起動時DDL毎回実行・ロールバック不可・スキーマ3箇所重複） | `src/lib/db-postgres.ts:15-65` 等 | マイグレーションファイル管理に移行（P1） |

### High（商用運用に必要だが未実装）

| ID | 問題 | 対策（対応フェーズ） |
| --- | --- | --- |
| H1 | 決済未実装（注文は無料のテスト注文のみ） | Stripe Checkout + Webhook署名検証（P2） |
| H2 | カート・チェックアウトフロー未実装（単品購入不可） | カートDB＋チェックアウト（P2） |
| H3 | 在庫・ロット・賞味期限管理なし | inventory_lots＋引当トランザクション（P3） |
| H4 | 商品管理CRUDなし（商品データがコードハードコード） | 管理画面商品CRUD＋DB駆動カタログ（P1） |
| H5 | 商品画像なし | 画像アップロード＋オブジェクトストレージ（P1/P4） |
| H6 | 送料が仮データ・管理画面で編集不可・為替固定 | shipping_rates/methods テーブル＋管理UI（P1/P3） |
| H7 | 注文通知メールなし（受注に気づけない） | Resend連携＋email_logs（P5） |
| H8 | 法的ページなし（利用規約・プライバシー・返品・アレルゲン） | 法的ページ一式（P6） |
| H9 | 食品輸出コンプライアンス未対応（FDA Prior Notice・HSコード・表示規制） | export_compliance＋国別販売可否（P3） |
| H10 | 顧客管理テーブルなし | customers / customer_addresses（P2） |
| H11 | 監視・エラートラッキング・DBバックアップなし | Sentry＋Neon PITR＋アラート（P1/P7） |
| H12 | テストなし（ユニット/E2E） | Playwright E2E（P7） |
| H13 | SEO基盤なし（robots/sitemap/構造化データ/OGP、404確認済み） | SEO一式（P6） |
| H14 | デモ/テスト/本番モードの分離なし（デモ表記・サンプル住所がコード直書き） | `APP_MODE`＋store_settings（P3） |

### Medium（品質・UX上の改善点）

| ID | 問題 | 対策（対応フェーズ） |
| --- | --- | --- |
| M1 | ヘッダーナビがモバイルで未折りたたみ | ハンバーガーメニュー（P4） |
| M2 | アクセシビリティ（focus-visible、コントラスト、ラベル） | WCAG対応（P4） |
| M3 | 注文一覧にページング・検索・絞り込みなし | 管理画面改善（P5） |
| M4 | status等がTEXTでCHECK制約なし | マイグレーションで制約追加（P1） |
| M5 | カスタム404/500ページなし | エラーページ整備（P4） |
| M6 | 商品データの二重管理（TSとDB seed） | DB一元化（P1） |
| M7 | `rejectUnauthorized: false` | CA検証の検討（P1） |
| M8 | アクセス分析なし（GA等） | 分析導入（P7） |
| M9 | スキーマ3箇所重複による同期漏れリスク | マイグレーション一元化（P1） |

### Low（あれば良い改善点）

| ID | 問題 | 対策（対応フェーズ） |
| --- | --- | --- |
| L1 | faviconがデフォルト（`public/favicon.ico`） | ブランドfavicon（P4） |
| L2 | 独自ドメイン未接続 | ドメイン取得・接続（P7） |
| L3 | 多言語対応方針未決定（現在英語のみ） | 方針決定（P6） |
| L4 | レビュー・お気に入り等の拡張なし | P2以降の拡張余地 |
| L5 | 管理画面のステータス文言・単位表記がコード直書き | store_settings化（P5） |

---

## 8. 監査の結論

1. **資産としての評価**: 認証（HMAC+timingSafeEqual）、サーバー側価格再計算、スナップショット方式、プリント対応の箱詰め指示書など、商用を見据えた堅実な実装が既にある。コードベースは小規模（約2,000行）で把握しやすく、拡張コストは低い
2. **商用化の主なブロッカー**: 決済・在庫・商品管理CRUD・法的・輸出コンプライアンスの5点。いずれも本計画（`docs/implementation-plan.md`）のP0（Phase 1–3）で解消される
3. **最優先で直すべきセキュリティ問題**: C1（PII露出）、C2（セッション鍵）、C3（レート制限）の3点は Phase 1 で対応
4. 既存のローカルSQLiteデータ（テスト注文3件）とNeon上の実データは、`schema/migration-v2.sql` が **ALTER（追加列のみ）+ 新規テーブル作成** のため保全される

## 9. 監査証跡（主要エビデンス）

- 全ソース精読: `src/` 42ファイル（app/storefront 8, app/admin 8, app/api 1, components 4, data 4, lib 9, その他）
- 本番HTTP検証: `GET /` 200 / `GET /seasonal-box` 200 / `GET /admin` 307→login / `POST /api/orders`（空・不正コード）400 / `GET /api/orders` 405 / `robots.txt` 404 / `sitemap.xml` 404
- DB確認: SQLite 注文3件（packed 2 / unpacked 1）
- git確認: working tree clean、`.env*` がgitignore対象であることを `git check-ignore` で確認
- デプロイ設定: `.vercel/project.json`（VercelプロジェクトID確認）、Neon接続はREADME記載のとおり
