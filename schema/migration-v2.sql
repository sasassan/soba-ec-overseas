-- ============================================================================
-- Soba House — Commercial v2 Schema Migration (PostgreSQL)
-- ============================================================================
-- Purpose : Extend the existing demo schema (v1) into the commercial schema.
--           - Existing tables (products / orders / order_items) are extended
--             with ADD COLUMN only. Existing columns are NOT altered, so all
--             current data is preserved.
--           - All new tables use CREATE TABLE IF NOT EXISTS.
--           - The file is idempotent and safe to re-run.
--
-- !!!  BEFORE RUNNING  !!!
--   1. Take a backup of the production database:
--        pg_dump "$DATABASE_URL" -Fc -f soba-backup-$(date +%F).dump
--      (Neon also provides point-in-time recovery; enable it.)
--   2. Run against a staging copy first and smoke-test the app.
--
-- Usage :
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f schema/migration-v2.sql
--
-- Conventions:
--   - Money : NUMERIC(10,2), currency USD (see store_settings.base_currency)
--   - Time  : TIMESTAMPTZ, DEFAULT now()
--   - IDs   : BIGSERIAL (orders-era tables) / UUID for carts
--   - Enum-like fields: TEXT + CHECK constraint
--   - "updated_at" is maintained by the application layer.
--   - Keep this file in sync with docs/architecture.md (section 3).
-- ============================================================================

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;  -- gen_random_uuid() for carts

-- ============================================================================
-- 1. NEW TABLES
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1.1 Product categories (manages the product catalog structure)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS product_categories (
  id          BIGSERIAL PRIMARY KEY,
  slug        TEXT NOT NULL UNIQUE,
  name_en     TEXT NOT NULL,
  name_ja     TEXT NOT NULL,
  sort_order  INTEGER NOT NULL DEFAULT 0,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------------
-- 1.2 Allergen master (FDA major-allergen flag for US labeling)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS allergens (
  id                  BIGSERIAL PRIMARY KEY,
  code                TEXT NOT NULL UNIQUE,
  name_en             TEXT NOT NULL,
  name_ja             TEXT NOT NULL,
  fda_major_allergen  BOOLEAN NOT NULL DEFAULT FALSE,
  display_order       INTEGER NOT NULL DEFAULT 0
);

-- ---------------------------------------------------------------------------
-- 1.3 Customers & addresses
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS customers (
  id               BIGSERIAL PRIMARY KEY,
  email            TEXT NOT NULL UNIQUE,
  name             TEXT,
  phone            TEXT,
  marketing_opt_in BOOLEAN NOT NULL DEFAULT FALSE,
  last_order_at    TIMESTAMPTZ,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS customer_addresses (
  id            BIGSERIAL PRIMARY KEY,
  customer_id   BIGINT NOT NULL REFERENCES customers(id) ON DELETE CASCADE,
  address_line1 TEXT NOT NULL,
  address_line2 TEXT NOT NULL DEFAULT '',
  city          TEXT NOT NULL,
  state         TEXT NOT NULL,
  postal_code   TEXT NOT NULL,
  country       TEXT NOT NULL,
  is_default    BOOLEAN NOT NULL DEFAULT FALSE,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------------
-- 1.4 Staff & roles (replaces the single shared ADMIN_PASSWORD model)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS staff_roles (
  id          BIGSERIAL PRIMARY KEY,
  slug        TEXT NOT NULL UNIQUE,
  name_en     TEXT NOT NULL,
  name_ja     TEXT NOT NULL,
  permissions JSONB NOT NULL DEFAULT '{}'::jsonb
);

CREATE TABLE IF NOT EXISTS staff (
  id             BIGSERIAL PRIMARY KEY,
  role_id        BIGINT NOT NULL REFERENCES staff_roles(id),
  email          TEXT NOT NULL UNIQUE,
  name           TEXT NOT NULL,
  password_hash  TEXT NOT NULL,                -- argon2/bcrypt
  totp_secret    TEXT,
  totp_enabled   BOOLEAN NOT NULL DEFAULT FALSE,
  is_active      BOOLEAN NOT NULL DEFAULT TRUE,
  last_login_at  TIMESTAMPTZ,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------------
-- 1.5 Shipping methods & editable rate tables
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS shipping_methods (
  id                 BIGSERIAL PRIMARY KEY,
  slug               TEXT NOT NULL UNIQUE,
  name_en            TEXT NOT NULL,
  name_ja            TEXT NOT NULL,
  carrier            TEXT,
  tracking_supported BOOLEAN NOT NULL DEFAULT TRUE,
  min_weight_g       INTEGER NOT NULL DEFAULT 0,
  max_weight_g       INTEGER,
  active             BOOLEAN NOT NULL DEFAULT TRUE,
  sort_order         INTEGER NOT NULL DEFAULT 0,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS shipping_rates (
  id                 BIGSERIAL PRIMARY KEY,
  shipping_method_id BIGINT NOT NULL REFERENCES shipping_methods(id) ON DELETE CASCADE,
  country_code       TEXT NOT NULL DEFAULT 'US',
  up_to_weight_g     INTEGER NOT NULL,         -- upper bound (inclusive), grams
  price_usd          NUMERIC(10,2) NOT NULL,
  effective_from     DATE NOT NULL DEFAULT CURRENT_DATE,
  effective_to       DATE,                     -- NULL = currently effective
  provisional        BOOLEAN NOT NULL DEFAULT TRUE, -- TRUE until re-measured rates
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT shipping_rates_method_country_weight_from_key
    UNIQUE (shipping_method_id, country_code, up_to_weight_g, effective_from)
);

-- ---------------------------------------------------------------------------
-- 1.6 Cart (guest or customer, expires after 30 days)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS cart (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  customer_id BIGINT REFERENCES customers(id) ON DELETE CASCADE,
  currency    TEXT NOT NULL DEFAULT 'USD',
  coupon_code TEXT,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  expires_at  TIMESTAMPTZ NOT NULL DEFAULT now() + interval '30 days'
);

CREATE TABLE IF NOT EXISTS cart_items (
  id           BIGSERIAL PRIMARY KEY,
  cart_id      UUID NOT NULL REFERENCES cart(id) ON DELETE CASCADE,
  product_code TEXT NOT NULL REFERENCES products(code) ON DELETE CASCADE,
  quantity     INTEGER NOT NULL CHECK (quantity > 0),
  added_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT cart_items_cart_product_key UNIQUE (cart_id, product_code)
);

-- ---------------------------------------------------------------------------
-- 1.7 Payments (one row per Stripe payment attempt)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS payments (
  id                            BIGSERIAL PRIMARY KEY,
  order_id                      BIGINT NOT NULL REFERENCES orders(id) ON DELETE CASCADE,
  provider                      TEXT NOT NULL DEFAULT 'stripe',
  provider_payment_intent_id    TEXT,
  provider_checkout_session_id  TEXT,
  amount_usd                    NUMERIC(10,2) NOT NULL,
  currency                      TEXT NOT NULL DEFAULT 'USD',
  status                        TEXT NOT NULL DEFAULT 'pending',
  idempotency_key               TEXT UNIQUE,
  paid_at                       TIMESTAMPTZ,
  refunded_at                   TIMESTAMPTZ,
  failure_reason                TEXT,
  metadata                      JSONB,
  created_at                    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at                    TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT payments_status_check CHECK (status IN (
    'pending','processing','succeeded','failed','refunded','partially_refunded','canceled'
  ))
);

-- ---------------------------------------------------------------------------
-- 1.8 Coupons
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS coupons (
  id                  BIGSERIAL PRIMARY KEY,
  code                TEXT NOT NULL UNIQUE,
  discount_type       TEXT NOT NULL CHECK (discount_type IN ('percent','fixed')),
  discount_value      NUMERIC(10,2) NOT NULL,
  min_subtotal_usd    NUMERIC(10,2) NOT NULL DEFAULT 0,
  max_uses            INTEGER,
  per_customer_limit  INTEGER NOT NULL DEFAULT 1,
  starts_at           TIMESTAMPTZ,
  ends_at             TIMESTAMPTZ,
  active              BOOLEAN NOT NULL DEFAULT TRUE,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS coupon_usage (
  id          BIGSERIAL PRIMARY KEY,
  coupon_id   BIGINT NOT NULL REFERENCES coupons(id),
  order_id    BIGINT REFERENCES orders(id) ON DELETE SET NULL,
  customer_id BIGINT REFERENCES customers(id) ON DELETE SET NULL,
  used_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------------
-- 1.9 Product x allergen mapping (contains=true / cross-contact=false)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS product_allergens (
  product_code TEXT NOT NULL REFERENCES products(code) ON DELETE CASCADE,
  allergen_id  BIGINT NOT NULL REFERENCES allergens(id) ON DELETE CASCADE,
  contains     BOOLEAN NOT NULL DEFAULT TRUE, -- TRUE=ingredient, FALSE=cross-contact
  note         TEXT,
  PRIMARY KEY (product_code, allergen_id)
);

-- ---------------------------------------------------------------------------
-- 1.10 Product images (object storage keys)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS product_images (
  id           BIGSERIAL PRIMARY KEY,
  product_code TEXT NOT NULL REFERENCES products(code) ON DELETE CASCADE,
  storage_key  TEXT NOT NULL UNIQUE,
  alt_en       TEXT NOT NULL DEFAULT '',
  alt_ja       TEXT NOT NULL DEFAULT '',
  sort_order   INTEGER NOT NULL DEFAULT 0,
  is_primary   BOOLEAN NOT NULL DEFAULT FALSE,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------------
-- 1.11 Inventory lots (batch / best-before management)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS inventory_lots (
  id                  BIGSERIAL PRIMARY KEY,
  lot_number          TEXT NOT NULL UNIQUE,
  product_code        TEXT NOT NULL REFERENCES products(code) ON DELETE RESTRICT,
  quantity_received   INTEGER NOT NULL DEFAULT 0 CHECK (quantity_received >= 0),
  quantity_reserved   INTEGER NOT NULL DEFAULT 0 CHECK (quantity_reserved >= 0),
  quantity_remaining  INTEGER NOT NULL DEFAULT 0 CHECK (quantity_remaining >= 0),
  best_before_date    DATE,
  manufactured_at     DATE,
  received_at         TIMESTAMPTZ,
  notes               TEXT,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------------
-- 1.12 Audit log (all admin mutations)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS audit_logs (
  id          BIGSERIAL PRIMARY KEY,
  staff_id    BIGINT REFERENCES staff(id) ON DELETE SET NULL,
  action      TEXT NOT NULL,                   -- e.g. 'product.update', 'order.refund'
  entity_type TEXT NOT NULL,
  entity_id   TEXT,
  old_values  JSONB,
  new_values  JSONB,
  ip_address  TEXT,
  user_agent  TEXT,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------------
-- 1.13 Food export compliance (per country, per product)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS export_compliance (
  id                        BIGSERIAL PRIMARY KEY,
  country_code              TEXT NOT NULL,
  product_code              TEXT REFERENCES products(code) ON DELETE CASCADE,
  hs_code                   TEXT,
  fda_prior_notice_required BOOLEAN NOT NULL DEFAULT FALSE,
  import_permit_required    BOOLEAN NOT NULL DEFAULT FALSE,
  labeling_requirements     TEXT,
  restrictions_notes        TEXT,
  allowed                   BOOLEAN NOT NULL DEFAULT TRUE,
  last_verified_at          DATE,
  verified_by               BIGINT REFERENCES staff(id),
  created_at                TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at                TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------------
-- 1.14 Per-country product availability gate
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS product_country_availability (
  product_code TEXT NOT NULL REFERENCES products(code) ON DELETE CASCADE,
  country_code TEXT NOT NULL,
  available    BOOLEAN NOT NULL DEFAULT TRUE,
  reason       TEXT,
  updated_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (product_code, country_code)
);

-- ---------------------------------------------------------------------------
-- 1.15 Recipes
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS recipes (
  id                 BIGSERIAL PRIMARY KEY,
  slug               TEXT NOT NULL UNIQUE,
  product_code       TEXT REFERENCES products(code) ON DELETE SET NULL,
  title_en           TEXT NOT NULL,
  title_ja           TEXT NOT NULL,
  description        TEXT,
  servings           INTEGER,
  prep_time_minutes  INTEGER,
  difficulty         TEXT CHECK (difficulty IN ('easy','medium','advanced')),
  image_storage_key  TEXT,
  qr_target_path     TEXT,                     -- path printed on packaging QR
  published          BOOLEAN NOT NULL DEFAULT FALSE,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS recipe_steps (
  id                 BIGSERIAL PRIMARY KEY,
  recipe_id          BIGINT NOT NULL REFERENCES recipes(id) ON DELETE CASCADE,
  step_number        INTEGER NOT NULL,
  instruction_en     TEXT NOT NULL,
  instruction_ja     TEXT,
  image_storage_key  TEXT,
  CONSTRAINT recipe_steps_recipe_step_key UNIQUE (recipe_id, step_number)
);

-- ---------------------------------------------------------------------------
-- 1.16 Email sending history (Resend)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS email_logs (
  id                  BIGSERIAL PRIMARY KEY,
  order_id            BIGINT REFERENCES orders(id) ON DELETE SET NULL,
  customer_id         BIGINT REFERENCES customers(id) ON DELETE SET NULL,
  to_email            TEXT NOT NULL,
  subject             TEXT NOT NULL,
  template_key        TEXT NOT NULL,           -- 'order_confirmation', 'shipped', ...
  provider            TEXT NOT NULL DEFAULT 'resend',
  provider_message_id TEXT,
  status              TEXT NOT NULL DEFAULT 'queued',
  opened_at           TIMESTAMPTZ,
  clicked_at          TIMESTAMPTZ,
  error               TEXT,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT email_logs_status_check CHECK (status IN (
    'queued','sent','delivered','opened','clicked','bounced','failed'
  ))
);

-- ---------------------------------------------------------------------------
-- 1.17 Store settings (business info, ToS URLs, app mode, FX rate, ...)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS store_settings (
  key        TEXT PRIMARY KEY,
  value      JSONB NOT NULL,
  updated_by BIGINT REFERENCES staff(id),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------------
-- 1.18 Go-live checklist
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS go_live_checklist (
  id            BIGSERIAL PRIMARY KEY,
  phase         TEXT NOT NULL,                 -- payments|shipping|products|legal|security|ops
  item          TEXT NOT NULL,
  description   TEXT,
  status        TEXT NOT NULL DEFAULT 'pending',
  required_role TEXT,                          -- which role must sign off
  completed_by  BIGINT REFERENCES staff(id),
  completed_at  TIMESTAMPTZ,
  notes         TEXT,
  sort_order    INTEGER NOT NULL DEFAULT 0,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  CONSTRAINT go_live_checklist_status_check CHECK (status IN (
    'pending','in_progress','completed','blocked','waived'
  ))
);

-- ---------------------------------------------------------------------------
-- 1.19 Packing workflow (per-order fulfillment steps)
-- ---------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS packing_workflow (
  id                  BIGSERIAL PRIMARY KEY,
  order_id            BIGINT NOT NULL REFERENCES orders(id) ON DELETE CASCADE,
  step                TEXT NOT NULL,
  status              TEXT NOT NULL DEFAULT 'pending',
  assigned_staff_id   BIGINT REFERENCES staff(id),
  completed_staff_id  BIGINT REFERENCES staff(id),
  started_at          TIMESTAMPTZ,
  completed_at        TIMESTAMPTZ,
  notes               TEXT,
  CONSTRAINT packing_workflow_order_step_key UNIQUE (order_id, step),
  CONSTRAINT packing_workflow_step_check CHECK (step IN (
    'picking','verification','shipping','handed_to_carrier'
  )),
  CONSTRAINT packing_workflow_status_check CHECK (status IN (
    'pending','in_progress','completed','skipped'
  ))
);

-- ============================================================================
-- 2. EXTEND EXISTING TABLES (additive only — existing data is preserved)
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 2.1 products: SKU, manufacturer, origin, buckwheat ratio, nutrition,
--     allergens, cross-contact, HS code, cost, stock, publishing, and the
--     full catalog content currently hardcoded in src/data/products.ts
-- ---------------------------------------------------------------------------
ALTER TABLE products
  ADD COLUMN IF NOT EXISTS sku TEXT,
  ADD COLUMN IF NOT EXISTS category_id BIGINT REFERENCES product_categories(id),
  ADD COLUMN IF NOT EXISTS manufacturer_name TEXT,
  ADD COLUMN IF NOT EXISTS origin_prefecture TEXT,
  ADD COLUMN IF NOT EXISTS origin_country TEXT,
  ADD COLUMN IF NOT EXISTS buckwheat_ratio_percent INTEGER,
  ADD COLUMN IF NOT EXISTS nutrition_facts JSONB,
  ADD COLUMN IF NOT EXISTS allergen_statement_en TEXT,
  ADD COLUMN IF NOT EXISTS allergen_statement_ja TEXT,
  ADD COLUMN IF NOT EXISTS cross_contact_statement TEXT,
  ADD COLUMN IF NOT EXISTS hs_code TEXT,
  ADD COLUMN IF NOT EXISTS cost_usd NUMERIC(10,2),
  ADD COLUMN IF NOT EXISTS stock_quantity INTEGER NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS is_published BOOLEAN NOT NULL DEFAULT FALSE,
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

-- ---------------------------------------------------------------------------
-- 2.2 orders: customer link, Stripe/payment state, cancel/refund, tracking,
--     idempotency, audit metadata. `status` keeps its fulfillment meaning;
--     `payment_status` is introduced for payment state.
-- ---------------------------------------------------------------------------
ALTER TABLE orders
  ADD COLUMN IF NOT EXISTS customer_id BIGINT REFERENCES customers(id),
  ADD COLUMN IF NOT EXISTS currency TEXT NOT NULL DEFAULT 'USD',
  ADD COLUMN IF NOT EXISTS discount_usd NUMERIC(10,2) NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS coupon_code TEXT,
  ADD COLUMN IF NOT EXISTS payment_status TEXT NOT NULL DEFAULT 'pending',
  ADD COLUMN IF NOT EXISTS shipping_method_id BIGINT REFERENCES shipping_methods(id),
  ADD COLUMN IF NOT EXISTS tracking_number TEXT,
  ADD COLUMN IF NOT EXISTS tracking_carrier TEXT,
  ADD COLUMN IF NOT EXISTS shipped_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS cancelled_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS cancel_reason TEXT,
  ADD COLUMN IF NOT EXISTS refund_status TEXT NOT NULL DEFAULT 'none',
  ADD COLUMN IF NOT EXISTS idempotency_key TEXT,
  ADD COLUMN IF NOT EXISTS ip_address TEXT,
  ADD COLUMN IF NOT EXISTS notes TEXT,
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT now();

-- ---------------------------------------------------------------------------
-- 2.3 order_items: lot number, unit cost snapshot, allergen/compliance
--     snapshot for packing & customs documents and margin analysis.
-- ---------------------------------------------------------------------------
ALTER TABLE order_items
  ADD COLUMN IF NOT EXISTS lot_number TEXT,
  ADD COLUMN IF NOT EXISTS unit_cost_usd NUMERIC(10,2),
  ADD COLUMN IF NOT EXISTS buckwheat_ratio_percent INTEGER,
  ADD COLUMN IF NOT EXISTS gluten_free BOOLEAN,
  ADD COLUMN IF NOT EXISTS hs_code TEXT;

-- ============================================================================
-- 3. CHECK CONSTRAINTS ON EXISTING TABLES (added idempotently)
-- ============================================================================
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'orders_status_check') THEN
    ALTER TABLE orders ADD CONSTRAINT orders_status_check
      CHECK (status IN ('unpacked','packed','shipped','cancelled'));
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'orders_payment_status_check') THEN
    ALTER TABLE orders ADD CONSTRAINT orders_payment_status_check
      CHECK (payment_status IN ('pending','paid','failed','refunded','partially_refunded','cancelled'));
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'orders_refund_status_check') THEN
    ALTER TABLE orders ADD CONSTRAINT orders_refund_status_check
      CHECK (refund_status IN ('none','partial','full'));
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'products_buckwheat_ratio_check') THEN
    ALTER TABLE products ADD CONSTRAINT products_buckwheat_ratio_check
      CHECK (buckwheat_ratio_percent IS NULL OR buckwheat_ratio_percent BETWEEN 0 AND 100);
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'products_stock_nonnegative_check') THEN
    ALTER TABLE products ADD CONSTRAINT products_stock_nonnegative_check
      CHECK (stock_quantity >= 0);
  END IF;
END $$;

-- ============================================================================
-- 4. INDEXES
-- ============================================================================
CREATE UNIQUE INDEX IF NOT EXISTS orders_idempotency_key_unique_idx
  ON orders (idempotency_key) WHERE idempotency_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS orders_customer_id_idx      ON orders (customer_id);
CREATE INDEX IF NOT EXISTS orders_payment_status_idx   ON orders (payment_status);
CREATE INDEX IF NOT EXISTS orders_created_at_idx       ON orders (created_at DESC);

CREATE INDEX IF NOT EXISTS product_images_product_code_idx ON product_images (product_code);
CREATE INDEX IF NOT EXISTS product_allergens_allergen_id_idx ON product_allergens (allergen_id);
CREATE INDEX IF NOT EXISTS inventory_lots_product_code_idx  ON inventory_lots (product_code);
CREATE INDEX IF NOT EXISTS inventory_lots_best_before_idx   ON inventory_lots (best_before_date);
CREATE INDEX IF NOT EXISTS cart_items_product_code_idx      ON cart_items (product_code);
CREATE INDEX IF NOT EXISTS cart_expires_at_idx              ON cart (expires_at);
CREATE INDEX IF NOT EXISTS shipping_rates_country_idx       ON shipping_rates (country_code);
CREATE INDEX IF NOT EXISTS payments_order_id_idx            ON payments (order_id);
CREATE INDEX IF NOT EXISTS coupon_usage_coupon_id_idx       ON coupon_usage (coupon_id);
CREATE INDEX IF NOT EXISTS coupon_usage_customer_id_idx     ON coupon_usage (customer_id);
CREATE INDEX IF NOT EXISTS audit_logs_created_at_idx        ON audit_logs (created_at DESC);
CREATE INDEX IF NOT EXISTS audit_logs_entity_idx            ON audit_logs (entity_type, entity_id);
CREATE INDEX IF NOT EXISTS export_compliance_country_idx    ON export_compliance (country_code);
CREATE INDEX IF NOT EXISTS recipes_product_code_idx         ON recipes (product_code);
CREATE INDEX IF NOT EXISTS email_logs_order_id_idx          ON email_logs (order_id);
CREATE INDEX IF NOT EXISTS email_logs_created_at_idx        ON email_logs (created_at DESC);
CREATE INDEX IF NOT EXISTS packing_workflow_status_idx      ON packing_workflow (status);
CREATE INDEX IF NOT EXISTS customer_addresses_customer_idx  ON customer_addresses (customer_id);

-- ============================================================================
-- 5. SEED DATA (initial reference data; the app manages these afterwards)
-- ============================================================================

-- Categories (matches the current src/data/products.ts categories)
INSERT INTO product_categories (slug, name_en, name_ja, sort_order) VALUES
  ('noodle', 'Dried Noodles', '乾麺', 1),
  ('tsuyu',  'Tsuyu Broth',   'つゆ', 2)
ON CONFLICT (slug) DO NOTHING;

-- Allergen master. fda_major_allergen = one of the FDA "major food allergens"
-- (milk, eggs, fish, crustacean shellfish, tree nuts, peanuts, wheat, soybeans,
-- sesame). Buckwheat is NOT an FDA major allergen but MUST still be declared
-- for this product line.
INSERT INTO allergens (code, name_en, name_ja, fda_major_allergen, display_order) VALUES
  ('buckwheat', 'Buckwheat', 'そば',   FALSE, 1),
  ('wheat',     'Wheat',     '小麦',   TRUE,  2),
  ('soy',       'Soybean',   '大豆',   TRUE,  3),
  ('fish',      'Fish',      '魚類',   TRUE,  4)
ON CONFLICT (code) DO NOTHING;

-- Roles. Permissions are checked per endpoint/action (see docs/architecture.md
-- section 4). Adjust the JSONB after review of each admin screen.
INSERT INTO staff_roles (slug, name_en, name_ja, permissions) VALUES
  ('owner',       'Owner',              'オーナー',        '{"all": true}'::jsonb),
  ('admin',       'Administrator',      '管理者',          '{"products":["read","write"],"categories":["read","write"],"orders":["read","write"],"shipping":["read","write"],"coupons":["read","write"],"settings":["read","write"],"compliance":["read","write"],"content":["read","write"],"customers":["read"],"audit":["read"]}'::jsonb),
  ('fulfillment', 'Fulfillment',        '梱包・発送',      '{"orders":["read","write"],"packing":["read","write"],"shipping":["read","write"],"inventory":["read","write"]}'::jsonb),
  ('cs',          'Customer Support',   'カスタマーサポート', '{"orders":["read"],"customers":["read","write"],"refunds":["request"]}'::jsonb)
ON CONFLICT (slug) DO NOTHING;

-- Shipping methods. The first one matches the current demo method.
INSERT INTO shipping_methods
  (slug, name_en, name_ja, carrier, tracking_supported, min_weight_g, max_weight_g, sort_order)
VALUES
  ('jp-air-packet-us', 'Japan Post International AIR PACKET',
   '日本郵便 国際エアパケット', 'Japan Post', TRUE, 0, 2000, 1),
  ('ems', 'EMS (Express Mail Service)', 'EMS', 'Japan Post', TRUE, 0, 30000, 2),
  ('dhl-express', 'DHL Express', 'DHLエクスプレス', 'DHL', TRUE, 0, 30000, 3)
ON CONFLICT (slug) DO NOTHING;

-- Shipping rates: seed the current demo rates (Japan Post AIR PACKET, Zone 4
-- US, 100g bands, JPY→USD at assumed 150) marked provisional until re-measured.
INSERT INTO shipping_rates
  (shipping_method_id, country_code, up_to_weight_g, price_usd, provisional)
SELECT m.id, v.country_code, v.up_to_weight_g, v.price_usd, TRUE
FROM shipping_methods m,
     (VALUES
        ('US',  100,  8.00), ('US',  200,  9.40), ('US',  300, 10.80),
        ('US',  400, 12.20), ('US',  500, 13.60), ('US',  600, 15.00),
        ('US',  700, 16.40), ('US',  800, 17.80), ('US',  900, 19.20),
        ('US', 1000, 20.60), ('US', 1100, 22.00), ('US', 1200, 23.40),
        ('US', 1300, 24.80), ('US', 1400, 26.20), ('US', 1500, 27.60),
        ('US', 1600, 29.00), ('US', 1700, 30.40), ('US', 1800, 31.80),
        ('US', 1900, 33.20), ('US', 2000, 34.60)
     ) AS v(country_code, up_to_weight_g, price_usd)
WHERE m.slug = 'jp-air-packet-us'
ON CONFLICT (shipping_method_id, country_code, up_to_weight_g, effective_from)
DO NOTHING;

-- Store settings defaults
INSERT INTO store_settings (key, value) VALUES
  ('app_mode',                  '"demo"'::jsonb),
  ('base_currency',             '"USD"'::jsonb),
  ('shipping_origin_country',   '"JP"'::jsonb),
  ('exchange_rate_jpy_usd',     '150'::jsonb),
  ('packaging_weight_grams',    '120'::jsonb),
  ('box_content_weight_limit_g','2200'::jsonb)
ON CONFLICT (key) DO NOTHING;

-- Go-live checklist initial items (extend in the admin screen)
INSERT INTO go_live_checklist (phase, item, description, required_role, sort_order) VALUES
  ('payments',  'Stripe production keys configured and tested',       'Live keys only in APP_MODE=live',                    'owner', 1),
  ('payments',  'Refund/cancel flow verified',                        'Refund through Stripe and the admin screen',         'owner', 2),
  ('shipping',  'Real product weights measured',                      'Replace provisional packaging weights',              'fulfillment', 3),
  ('shipping',  'Shipping rates re-confirmed with carrier',           'Update shipping_rates and clear provisional flag',   'admin', 4),
  ('products',  'Allergen labels transcribed from manufacturer',      'No AI-generated allergen data',                      'admin', 5),
  ('legal',     'Terms / Privacy / Refund policies published',        'Lawyer-reviewed before publication',                 'owner', 6),
  ('security',  '2FA enforced for owner account',                     'TOTP enabled',                                       'owner', 7),
  ('ops',       'Order notification emails verified end-to-end',      'Order confirmation + shipping notification',         'owner', 8)
ON CONFLICT DO NOTHING;

COMMIT;

-- ============================================================================
-- Post-apply verification queries
-- ============================================================================
-- \d products
-- \d orders
-- SELECT code, name_en, price_usd FROM products ORDER BY code;
-- SELECT count(*) AS existing_orders_preserved FROM orders;
-- ============================================================================
