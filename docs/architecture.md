# Soba House 商用アーキテクチャ設計書

- 対象: 商用ECプラットフォーム「Soba House」（Next.js 16 App Router + PostgreSQL）
- 関連ドキュメント: `docs/audit-report.md`（現状監査）、`docs/implementation-plan.md`（7フェーズ実装計画）、`schema/migration-v2.sql`（完全DDL）
- 本ドキュメントは設計方針・スキーマ要点・API・画面構成を示す。**完全なSQLは `schema/migration-v2.sql` が正**（本ドキュメント内のSQLは要点説明用の抜粋）

---

## 1. 設計方針と前提

1. **既存技術スタックを踏襲**: Next.js 16.4.6（App Router / Server Actions / Route Handlers / Turbopack）+ React 19 + TypeScript + Tailwind CSS 4。新規フレームワーク・ORMは導入せず、既存の `pg` ドライバを拡張する（学習コスト・移行リスク最小化）
2. **DBを唯一の真実とする**: 商品カタログ・送料・設定はすべてPostgreSQLに移し、`src/data/*.ts` は初期シードデータのみに使用。画面はDB読み取りへ全面移行
3. **既存データ保全**: v2マイグレーションは既存テーブルへの **追加列（ADD COLUMN）と新規テーブル作成のみ**。既存カラムの変更・削除・NOT NULL化（既存行がある列）は行わない。新規列のNOT NULLはすべてDEFAULT付き
4. **決済はStripe Checkout**: テストモード→本番モード切替は環境変数＋`store_settings` で制御。Webhook署名検証必須、冪等性キー必須
5. **権限モデル**: 単一パスワード廃止 → `staff`（個人ID）+ `staff_roles`（オーナー/管理者/受注/梱包/発送/CS）に移行。全管理操作は監査ログへ記録
6. **モード分離**: `APP_MODE = demo | test | live`（環境変数＋`store_settings.app_mode`）。demoは決済不可＋デモバナー、testはStripeテストモード、liveのみ本番決済
7. **アレルゲン・輸出情報は製造元表示ベース**: AIによる推測・生成を禁止。製造元ラベル・成分表を転記し、`last_verified_at` / `verified_by` で確認履歴を残す
8. **通貨はUSD固定**（フェーズ6で多通貨を再検討）。金額は `NUMERIC(10,2)`
9. **採番は衝突しない方式へ**: 注文番号は連番ベース（PostgreSQL SEQUENCE）＋プレフィックス

---

## 2. 全体アーキテクチャ

```mermaid
flowchart LR
    subgraph 顧客 [顧客]
        C[ブラウザ<br/>ストアフロント]
    end
    subgraph スタッフ [スタッフ]
        S[ブラウザ<br/>管理画面]
    end
    subgraph Vercel [Vercel (Next.js 16)]
        WEB[ストアフロント<br/>SSG/ISR/SSR]
        ADM[管理画面<br/>Server Components]
        API[API Route Handlers]
        SA[Server Actions]
    end
    subgraph 外部 [外部サービス]
        STRIPE[Stripe Checkout / Webhook]
        RESEND[Resend メール]
        STORAGE[オブジェクトストレージ<br/>商品画像/レシピ画像]
        CARRIER[配送業者API<br/>日本郵便等]
        SENTRY[Sentry 監視]
    end
    DB[(Neon PostgreSQL)]

    C --> WEB
    C --> API
    S --> ADM
    S --> SA
    WEB --> DB
    ADM --> DB
    API --> DB
    SA --> DB
    API --> STRIPE
    STRIPE -- 署名付きWebhook --> API
    ADM --> RESEND
    WEB --> STORAGE
    ADM --> STORAGE
    API --> CARRIER
    WEB --> SENTRY
    ADM --> SENTRY
```

### モジュール構成（`src/lib` 拡張方針）

| モジュール | 役割 |
| --- | --- |
| `db.ts` | ドライバ選択の廃止 → Postgres一本化（本番）。SQLiteはローカル開発用に残すが明示指定のみ |
| `db/migrations.ts` | 起動時DDL実行を廃止し、マイグレーションランナー（適用済みバージョン管理）へ |
| `auth.ts` | スタッフセッションv2（セッションID＋スタッフID＋HMAC、TOTP 2FA、レート制限連携） |
| `validation.ts` | zodスキーマ集約 |
| `audit.ts` | 監査ログ書き込みヘルパー |
| `cart.ts` / `checkout.ts` / `inventory.ts` / `shipping.ts` / `coupons.ts` / `export-compliance.ts` | ドメインロジック |
| `email.ts` | Resend送信＋`email_logs`記録 |
| `stripe.ts` | Stripeクライアント（Checkout Session作成、Webhook検証、返金） |

---

## 3. DBスキーマ設計

完全なDDLは `schema/migration-v2.sql`。以下に各テーブルの設計意図を示す。

### 3.1 ER概要

```mermaid
erDiagram
    products ||--o{ product_images : "has"
    products ||--o{ product_allergens : "mapped"
    allergens ||--o{ product_allergens : "referenced"
    product_categories ||--o{ products : "categorizes"
    products ||--o{ inventory_lots : "stocked as"
    products ||--o{ product_country_availability : "availability"
    products ||--o{ recipes : "featured in"
    recipes ||--o{ recipe_steps : "steps"
    customers ||--o{ orders : "places"
    customers ||--o{ customer_addresses : "has"
    customers ||--o{ cart : "owns"
    cart ||--o{ cart_items : "contains"
    orders ||--o{ order_items : "snapshots"
    orders ||--o{ payments : "paid by"
    orders ||--o{ packing_workflow : "fulfilled by"
    orders ||--o{ email_logs : "notified via"
    shipping_methods ||--o{ shipping_rates : "prices"
    coupons ||--o{ coupon_usage : "used"
    staff_roles ||--o{ staff : "grants"
    staff ||--o{ audit_logs : "acts in"
```

### 3.2 既存テーブルの拡張（ALTER）

#### products（商品マスタ）

追加する主な列:

```sql
ALTER TABLE products
  ADD COLUMN IF NOT EXISTS sku TEXT,
  ADD COLUMN IF NOT EXISTS category_id BIGINT REFERENCES product_categories(id),
  ADD COLUMN IF NOT EXISTS manufacturer_name TEXT,        -- 製造元（表示ベース）
  ADD COLUMN IF NOT EXISTS origin_prefecture TEXT,        -- 原産地（県）
  ADD COLUMN IF NOT EXISTS origin_country TEXT,           -- 原産国
  ADD COLUMN IF NOT EXISTS buckwheat_ratio_percent INTEGER, -- 蕎麦粉含有率（0-100, CHECK）
  ADD COLUMN IF NOT EXISTS nutrition_facts JSONB,         -- 栄養成分（100g当たり等、ラベル転記）
  ADD COLUMN IF NOT EXISTS allergen_statement_en TEXT,
  ADD COLUMN IF NOT EXISTS allergen_statement_ja TEXT,
  ADD COLUMN IF NOT EXISTS cross_contact_statement TEXT,  -- 交差接触表示（製造ライン）
  ADD COLUMN IF NOT EXISTS hs_code TEXT,                  -- 輸出HSコード
  ADD COLUMN IF NOT EXISTS cost_usd NUMERIC(10,2),        -- 仕入原価（1単位）
  ADD COLUMN IF NOT EXISTS stock_quantity INTEGER NOT NULL DEFAULT 0, -- 総在庫（lotsの合計と同期）
  ADD COLUMN IF NOT EXISTS is_published BOOLEAN NOT NULL DEFAULT FALSE, -- 公開設定
  -- カタログコンテンツ（src/data/products.ts のDB移行先）
  ADD COLUMN IF NOT EXISTS short_description TEXT,
  ADD COLUMN IF NOT EXISTS flavor_and_texture TEXT,
  ADD COLUMN IF NOT EXISTS ingredients TEXT,
  ADD COLUMN IF NOT EXISTS serving_cold TEXT,
  ADD COLUMN IF NOT EXISTS serving_hot TEXT,
  ADD COLUMN IF NOT EXISTS recommended_tsuyu TEXT,
  ADD COLUMN IF NOT EXISTS how_to_eat JSONB,
  ADD COLUMN IF NOT EXISTS tags TEXT[],
  ADD COLUMN IF NOT EXISTS gluten_free BOOLEAN,
  ADD COLUMN IF NOT EXISTS boil_time_minutes INTEGER,
  ADD COLUMN IF NOT EXISTS serving_size_g INTEGER,
  ADD COLUMN IF NOT EXISTS packaging_weight_g INTEGER,
  ADD COLUMN IF NOT EXISTS packaging_weight_provisional BOOLEAN NOT NULL DEFAULT TRUE,
  ADD COLUMN IF NOT EXISTS meta_title TEXT,
  ADD COLUMN IF NOT EXISTS meta_description TEXT,
  ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT now();
```

設計メモ:
- 既存の `category TEXT` は後方互換のため残し、`category_id` への移行をPhase 1で実施
- アレルゲンは列ではなく `product_allergens` リレーションで管理（含有/交差接触の別、エビデンス管理のため）
- 在庫は `stock_quantity`（表示・クイック判定用の合計値）と `inventory_lots`（真実）の二層。在庫操作は必ずトランザクション内で lots と合計値を同時更新

#### orders（注文ヘッダー）

```sql
ALTER TABLE orders
  ADD COLUMN IF NOT EXISTS customer_id BIGINT REFERENCES customers(id),
  ADD COLUMN IF NOT EXISTS currency TEXT NOT NULL DEFAULT 'USD',
  ADD COLUMN IF NOT EXISTS discount_usd NUMERIC(10,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS coupon_code TEXT,
  ADD COLUMN IF NOT EXISTS payment_status TEXT NOT NULL DEFAULT 'pending',
    -- pending | paid | failed | refunded | partially_refunded | cancelled
  ADD COLUMN IF NOT EXISTS shipping_method_id BIGINT REFERENCES shipping_methods(id),
  ADD COLUMN IF NOT EXISTS tracking_number TEXT,
  ADD COLUMN IF NOT EXISTS tracking_carrier TEXT,
  ADD COLUMN IF NOT EXISTS shipped_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS cancelled_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS cancel_reason TEXT,
  ADD COLUMN IF NOT EXISTS refund_status TEXT NOT NULL DEFAULT 'none',
    -- none | partial | full
  ADD COLUMN IF NOT EXISTS idempotency_key TEXT,
  ADD COLUMN IF NOT EXISTS ip_address TEXT,
  ADD COLUMN IF NOT EXISTS notes TEXT,
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT now();
```

- `status`（既存: unpacked/packed/shipped）は**フルフィルメント進捗**、`payment_status` は**決済状態**として役割を分離。CHECK制約をDOブロックで追加
- Stripeの詳細（PaymentIntent ID等）は orders に持たせず `payments` テーブルに分離（1注文=複数決済試行を許容）

#### order_items（注文明細）

```sql
ALTER TABLE order_items
  ADD COLUMN IF NOT EXISTS lot_number TEXT,             -- 出荷ロット番号（スナップショット）
  ADD COLUMN IF NOT EXISTS unit_cost_usd NUMERIC(10,2), -- 原価スナップショット（利益計算用）
  ADD COLUMN IF NOT EXISTS buckwheat_ratio_percent INTEGER,
  ADD COLUMN IF NOT EXISTS gluten_free BOOLEAN,
  ADD COLUMN IF NOT EXISTS hs_code TEXT;                -- 通関書類用スナップショット
```

設計メモ: 注文時点の商品属性・原価・ロットをスナップショットし、後日の商品マスタ変更・原価変更の影響を受けないようにする。利益計算は `unit_price_usd - unit_cost_usd` で行う。

### 3.3 新規テーブル（20テーブル）

| テーブル | 目的 | 主要カラム・制約 |
| --- | --- | --- |
| `product_categories` | カテゴリ管理 | slug UNIQUE, name_en/ja, sort_order。seed: noodle/tsuyu |
| `product_images` | 商品複数画像 | product_code FK, storage_key UNIQUE, alt_en/ja, sort_order, is_primary |
| `allergens` | アレルゲンマスタ | code UNIQUE, name_en/ja, fda_major_allergen（FDA主要8品目フラグ）, display_order。seed: そば/小麦/大豆/魚類 |
| `product_allergens` | 商品×アレルゲン | (product_code, allergen_id) PK, contains BOOLEAN（true=含有/false=交差接触）, note |
| `inventory_lots` | ロット・賞味期限 | lot_number UNIQUE, product_code FK, quantity_received/reserved/remaining, best_before_date, manufactured_at |
| `cart` / `cart_items` | カート | cart.id UUID, customer_id NULL可（ゲスト）, expires_at 30日, UNIQUE(cart_id, product_code) |
| `shipping_methods` | 配送方法 | slug UNIQUE, carrier, tracking_supported, min/max_weight_g, active。seed: 国際エアパケット/EMS/DHL |
| `shipping_rates` | 送料テーブル（管理画面編集可能） | method FK, country_code, up_to_weight_g, price_usd, effective_from/to（期間管理）, provisional |
| `payments` | Stripe決済記録 | order FK, provider, payment_intent/checkout_session ID, amount, status CHECK, idempotency_key UNIQUE, paid_at/refunded_at |
| `coupons` / `coupon_usage` | クーポン | code UNIQUE, percent/fixed, min_subtotal, max_uses, per_customer_limit, 有効期間 / 利用履歴 |
| `staff_roles` / `staff` | スタッフ・権限 | roles: slug UNIQUE + permissions JSONB / staff: email UNIQUE, password_hash（argon2/bcrypt）, totp_secret, is_active, last_login_at |
| `audit_logs` | 監査ログ | staff FK, action, entity_type/id, old/new JSONB, ip_address, user_agent |
| `export_compliance` | 国別食品輸出条件 | country_code + product_code（NULL=国共通）, hs_code, fda_prior_notice_required, import_permit_required, labeling_requirements, allowed, last_verified_at/verified_by |
| `product_country_availability` | 国別販売可否 | (product_code, country_code) PK, available, reason |
| `recipes` / `recipe_steps` | レシピ | slug UNIQUE, product_code FK（紐付け）, title/desc, servings, difficulty, qr_target_path, published / 手順・画像 |
| `email_logs` | メール送信履歴 | order/customer FK, template_key, provider, status（queued→delivered/bounced）, opened/clicked_at |
| `store_settings` | 店舗設定 | key PK, value JSONB, updated_by/at。事業者情報・規約URL・APP_MODE・為替等 |
| `go_live_checklist` | 販売開始チェックリスト | phase, item, status（pending→completed/blocked/waived）, completed_by/at |
| `packing_workflow` | 梱包ワークフロー | (order_id, step) UNIQUE, step=picking/verification/shipping/handed_to_carrier, status, assigned/completed staff, 各時刻 |
| `customers` / `customer_addresses` | 顧客管理 | email UNIQUE, name, marketing_opt_in, last_order_at / 複数住所（is_default） |

### 3.4 データ整合性の担保方針

1. **在庫引当**（Phase 3）: `UPDATE inventory_lots SET quantity_reserved = quantity_reserved + n WHERE lot_number = $1 AND quantity_remaining >= n` の条件付きUPDATEで**楽観的排他**（affected rows = 0 なら在庫不足）。行ロックによる直列化と併用
2. **二重決済防止**（Phase 2）: 注文APIに `Idempotency-Key` ヘッダ必須。`orders.idempotency_key` のUNIQUE（部分）インデックス＋Stripe側の冪等キーで三重防御
3. **スナップショット**（既存踏襲）: 価格・原価・ロット・HSコードを注文時点でコピー
4. **金額計算**: すべてサーバー側（クライアント金額は参照のみ）。クーポン適用・送料計算はサーバーで再検証
5. **soft state**: 商品の公開停止は `is_published=FALSE`（履歴・注文参照を破壊しない）

---

## 4. API設計

### 4.1 認証・認可方式

| 対象 | 方式 |
| --- | --- |
| 管理API / Server Actions | セッションCookie v2（セッションID＋staff_id＋HMAC-SHA256、`SESSION_SECRET` 必須化、7日→24h+スライディング、TOTP 2FA有効時は要2段階）＋ `staff_roles.permissions` JSONBによる権限チェック |
| ストアフロントAPI | 原則匿名（レート制限付き）。カートは署名付きカートCookie（またはログイン顧客ID） |
| Stripe Webhook | `Stripe-Signature` ヘッダのHMAC検証（`STRIPE_WEBHOOK_SECRET`） |
| レート制限 | ログイン: 5回/5分/IP（超えたら15分ロック）。注文API: 10回/分/IP。カートAPI: 60回/分/IP |

### 4.2 エンドポイント一覧

#### 公開（ストアフロント）

| メソッド | パス | 認証 | 概要 |
| --- | --- | --- | --- |
| GET | `/api/products` | なし | 公開商品一覧（カテゴリ・アレルゲン・価格帯フィルタ、ソート、ページング） |
| GET | `/api/products/[slug]` | なし | 商品詳細（画像・栄養・アレルゲン・在庫状態含む） |
| GET | `/api/shipping/rates?method=&country=&weight=` | なし | 送料見積（管理画面で設定したレートから計算） |
| GET | `/api/cart` | カートCookie | カート内容 |
| POST | `/api/cart/items` | カートCookie | カート追加（商品コード・数量。在庫チェック） |
| PATCH | `/api/cart/items/[id]` | カートCookie | 数量変更 |
| DELETE | `/api/cart/items/[id]` | カートCookie | 削除 |
| POST | `/api/checkout` | カートCookie | Stripe Checkout Session作成（Idempotency-Key必須。価格はサーバー再計算） |
| GET | `/api/orders/[orderNumber]?token=` | 注文トークン | 注文確認・配送状況（**PII保護**: 連番ID廃止、オーダー番号＋注文時発行トークンで照合。C1対策） |
| POST | `/api/webhooks/stripe` | Webhook署名 | `checkout.session.completed` → 注文確定・在庫確定・メール送信。`payment_intent.payment_failed` → 注文失敗処理 |
| GET | `/api/health` | なし | 死活監視（DB疎通含む） |

#### 管理（要スタッフ認証＋役割権限）

| メソッド | パス | 権限 | 概要 |
| --- | --- | --- | --- |
| POST | `/api/admin/auth/login` / `logout` | なし | ログイン（レート制限）／ログアウト。2FA有効時は `/auth/2fa` |
| GET/POST/PUT/DELETE | `/api/admin/products` `.../[code]` | products:write | 商品CRUD（画像アップロードURL発行含む） |
| GET/POST/PUT/DELETE | `/api/admin/categories` | products:write | カテゴリ管理 |
| GET/POST/PUT/DELETE | `/api/admin/inventory-lots` | inventory:write | ロット入庫・在庫調整 |
| GET | `/api/admin/orders` | orders:read | 注文一覧（検索・絞込・ページング） |
| GET/PATCH | `/api/admin/orders/[id]` | orders:write | 注文詳細・ステータス/追跡番号更新 |
| POST | `/api/admin/orders/[id]/refund` | refunds:write | 返金（Stripe Refund、金額検証） |
| GET/POST/PUT/DELETE | `/api/admin/shipping-methods` `/shipping-rates` | shipping:write | 送料テーブル管理 |
| GET/POST/PUT/DELETE | `/api/admin/coupons` | coupons:write | クーポン管理 |
| GET/POST/PUT/DELETE | `/api/admin/staff` `/roles` | staff:write | スタッフ・権限管理 |
| GET | `/api/admin/audit-logs` | audit:read | 監査ログ閲覧 |
| GET/PUT | `/api/admin/settings` | settings:write | 店舗設定（store_settings） |
| GET/POST/PUT/DELETE | `/api/admin/export-compliance` | compliance:write | 国別輸出条件管理 |
| GET/POST/PUT/DELETE | `/api/admin/recipes` | content:write | レシピ管理 |
| GET/POST/PUT | `/api/admin/packing/[orderId]` | packing:write | 梱包ワークフロー進捗 |
| GET | `/api/admin/customers` | customers:read | 顧客一覧・検索 |
| GET | `/api/admin/email-logs` | orders:read | メール履歴 |
| GET/PUT | `/api/admin/go-live-checklist` | settings:write | Go-Liveチェックリスト |
| GET | `/api/admin/dashboard` | orders:read | KPI集計（売上・注文・在庫アラート・利益） |

### 4.3 エラーレスポンス規約

```json
{ "error": { "code": "VALIDATION_ERROR", "message": "…", "fields": { "email": "invalid" } } }
```

- バリデーションは **zod** に統一。HTTPステータス: 400 検証エラー / 401 未認証 / 403 権限不足 / 404 / 409 冪等キー衝突・在庫不足 / 429 レート制限 / 500
- 管理API・Server Actionsは**すべて**監査ログへ記録（誰が・いつ・何を・変更前後）

---

## 5. 画面設計

### 5.1 ストアフロント（英語）

| 画面 | 構成要素（ワイヤーフレーム） |
| --- | --- |
| **トップページ `/`** | ①ヒーロー（キャッチコピー・CTA「Shop Boxes」）②産地・製法ストーリー（写真＋テキスト）③人気商品カルーセル④ボックスプラン3種（Starter/Tasting/Monthly）⑤好み診断CTA⑥蕎麦文化コラム⑦FAQ（アコーディオン）⑧ニュースレター登録⑨フッター（法的リンク・SNS） |
| **商品一覧 `/products`** | ヘッダー／フィルタサイドバー（カテゴリ・アレルゲン・グルテンフリー・価格帯）／ソート／商品カードグリッド（画像・タグ・価格・在庫バッジ）／ページング |
| **商品詳細 `/products/[slug]`** | 画像ギャラリー（複数画像＋サムネイル）／名前・価格・在庫／味覚チャート（レーダー: 香り・コシ・甘味・喉越し）／成分・栄養成分表／アレルゲン・交差接触表示（強調）／原産地・製造元／数量＋「Add to Cart」／おすすめつゆ／レシピリンク／QR（食べ方ページ）／関連商品 |
| **カート `/cart`** | 行一覧（画像・名・単価・数量スピナー・削除）／クーポン入力／送料見積（国・方法別）／合計／「Checkout」CTA |
| **チェックアウト `/checkout`** | ①配送先（保存住所 or 新規）②配送方法選択（料金・日数）③注文内容確認④Stripe Checkoutへリダイレクト |
| **注文確認 `/orders/[orderNumber]?token=`** | サマリー（品目・金額）／決済状態／配送追跡／レシピ・食べ方リンク／**PIIはトークン認証後にのみ表示** |
| **好み診断 `/quiz`** | 3–5問のステップ診断（味の好み・食感・調理法）→おすすめ商品＋ボックス提案 |
| **ボックスプラン `/boxes`** | Starter（1回）/ Tasting（1回・少量）/ Monthly（定期）プラン比較表→既存コンフィギュレータ（シーズナルボックス）統合 |
| **レシピ `/recipes` `/recipes/[slug]`** | 一覧（商品紐付けフィルタ）／詳細（手順・画像・材料）／印刷/PDF・QRコード |
| **法的ページ** | 利用規約／プライバシーポリシー／返品・返金ポリシー／アレルゲン情報／配送ポリシー／特定商取引法に基づく表記（事業者情報）／輸出・税関に関する注意 |

### 5.2 管理画面（日本語）

| 画面 | 構成要素 |
| --- | --- |
| **ログイン `/admin/login`** | メール＋パスワード（レート制限・失敗メッセージ）→TOTP 6桁入力（有効時） |
| **ダッシュボード `/admin`** | KPIカード（今日の売上・新規注文・未梱包数・在庫アラート・粗利）／売上グラフ／直近注文リスト |
| **商品管理 `/admin/products`** | 一覧（検索・フィルタ・公開状態切替）／編集フォーム（基本情報・画像アップロード・在庫・ロット・輸出情報・SEO）／新規作成 |
| **注文管理 `/admin/orders`** | 一覧（ページング・検索・支払/フルフィル状態フィルタ）／詳細（顧客・品目・決済履歴・返金ボタン・キャンセル） |
| **梱包ワークフロー `/admin/orders/[id]/packing`** | ステップ表示（ピッキング→検品→発送→キャリア引渡）＋スキャン入力（SKU/ロット）＋印刷用指示書（既存を流用・拡張） |
| **送料・配送方法 `/admin/shipping`** | 配送方法一覧／送料テーブル編集（国・重量帯・価格・適用期間）／実レートとの差分警告 |
| **クーポン `/admin/coupons`** | 一覧・作成（種類・値引・最低購入額・上限・期間）・利用状況 |
| **スタッフ `/admin/staff`** | 一覧・招待・役割付与・2FA設定・無効化 |
| **店舗設定 `/admin/settings`** | store_settings編集（事業者情報・利用規約URL・APP_MODE・為替・メールテンプレート） |
| **監査ログ `/admin/audit-logs`** | 期間・スタッフ・操作種別で検索、変更前後diff表示 |
| **輸出コンプライアンス `/admin/export-compliance`** | 国別条件マトリクス（HSコード・FDA Prior Notice要否・販売可否）・確認日・確認者 |
| **顧客管理 `/admin/customers`** | 一覧・検索・注文履歴・マーケ許可状態 |
| **レシピ `/admin/recipes`** | CRUD・商品紐付け・QRコード生成・プレビュー |
| **メールログ `/admin/email-logs`** | 送信履歴・配信状態・バウンス |
| **Go-Live `/admin/go-live`** | チェックリスト進捗（フェーズ別・担当役割・完了者）・全項目完了までliveモード切替不可のガード |

### 5.3 モード分離のUX

| モード | ストアフロント | 決済 | 管理画面 |
| --- | --- | --- | --- |
| demo | デモバナー表示、注文不可 or テスト注文のみ | 無効 | デモデータ操作可 |
| test | 通常表示＋テストバッジ | Stripeテストキー | テスト注文ラベル |
| live | 通常表示 | Stripe本番キー | Go-Liveチェックリスト100%完了時のみ有効 |

---

## 6. 非機能設計

| 項目 | 方針 |
| --- | --- |
| セキュリティ | 2FA（TOTP）／レート制限／監査ログ／`SESSION_SECRET`必須化／CSP等レスポンスヘッダ／Webhook署名検証／注文参照トークン化（PII保護） |
| データ保全 | Neon PITR（日次＋自動）／マイグレーションファイル管理（ロールバック可能）／本番DBの定期エクスポート |
| 監視 | Sentry（エラー）＋アップタイム監視＋Webhook失敗・在庫アラート（メール） |
| パフォーマンス | 商品一覧・詳細はISR（公開状態変更時にrevalidate）／画像最適化（next/image＋ストレージ）／注文系のみSSR |
| コンプライアンス | アレルゲン・輸出情報は製造元表示ベースで転記し検証履歴を記録。AI推測禁止。FDA Prior Notice送信は運用手順としてPhase 3で確立 |
| テスト | zodユニットテスト＋Playwright E2E（Phase 7）＋Stripeテストモードの回帰シナリオ |

## 7. データ移行方針

1. `schema/migration-v2.sql` を本番DBに適用（**適用前にバックアップ必須**。ADD COLUMN＋CREATE TABLE IF NOT EXISTS のみで既存データ無変更）
2. Phase 1で `src/data/products.ts` 等のデータを `products` テーブルへ移行（シード→管理画面で編集可能に）
3. Phase 1で既存テスト注文（`orders`）はそのまま保全。新列はDEFAULTで埋まるためアプリは正常動作
4. 移行後も `src/data/*.ts` は初期シード用として残す（マイグレーション実行時のみ参照）
