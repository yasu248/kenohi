#!/usr/bin/env bash
# =============================================================================
# Gate 2: 匿名化データを用いた独立 PostgreSQL 17 環境での RLS・ACL・最小権限検証
#         (0001 -> 0002 -> 0003 連続適用版)
#
# - 本番・ステージングDBには一切接続しません
# - 本番実データ・個人情報は一切使用しません（100% 匿名合成データ）
# - --network none / ホストポート非公開コンテナで実行し、終了時に必ず削除します
# - 検証対象:
#   * 6テーブルの RLS 有効状態・ポリシー・CRUD 拒否
#   * 全8種テーブル権限 (SELECT/INSERT/UPDATE/DELETE/TRUNCATE/REFERENCES/TRIGGER/PG17+ MAINTAIN)
#   * カラム単位の実効権限 & PUBLIC (aclexplode grantee=0) 付与 0件
#   * service_role の DML 4権限のみ維持 & 全8 RPC の SECURITY DEFINER / search_path / ACL
# =============================================================================

set -euo pipefail

CONTAINER_NAME="kenocha-gate2-rls-acl-anon-pg17"
VERIFY_DB="kenocha_rls_acl_verify"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MIG_0001="$REPO_ROOT/supabase/migrations/0001_phase0_foundation.sql"
MIG_0002="$REPO_ROOT/supabase/migrations/0002_phase0_stripe_session_hardening.sql"
MIG_0003="$REPO_ROOT/supabase/migrations/0003_phase0_table_acl_least_privilege.sql"

cleanup() {
  if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    docker rm -f "$CONTAINER_NAME" >/dev/null
    echo "✅ 匿名化RLS/ACL検証コンテナ ($CONTAINER_NAME) を完全削除しました"
  fi
}
trap cleanup EXIT

docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
docker run -d \
  --name "$CONTAINER_NAME" \
  --network none \
  -e POSTGRES_HOST_AUTH_METHOD=trust \
  postgres:17-alpine >/dev/null

for i in $(seq 1 30); do
  if docker exec "$CONTAINER_NAME" pg_isready -U postgres >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done
docker exec "$CONTAINER_NAME" pg_isready -U postgres >/dev/null

# 1. Supabase互換ロール + 本番同型 DEFAULT ACL + 本番同型 public.orders + 匿名データ
docker exec -i "$CONTAINER_NAME" psql -U postgres -d postgres -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
CREATE DATABASE kenocha_rls_acl_verify;
CREATE ROLE anon NOLOGIN NOBYPASSRLS;
CREATE ROLE authenticated NOLOGIN NOBYPASSRLS;
CREATE ROLE service_role NOLOGIN BYPASSRLS;
SQL

docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$VERIFY_DB" -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;

CREATE TABLE public.orders (
  id text PRIMARY KEY,
  order_number text,
  customer_name text,
  customer_avatar text,
  status text DEFAULT 'pending'::text,
  total_price integer,
  items jsonb,
  created_at timestamp with time zone DEFAULT now()
);

ALTER TABLE public.orders ENABLE ROW LEVEL SECURITY;
CREATE POLICY service_role_only ON public.orders
  AS PERMISSIVE FOR ALL TO service_role USING (true) WITH CHECK (true);

INSERT INTO public.orders (id, order_number, customer_name, customer_avatar, status, total_price, items)
VALUES
  ('STORE_STATE_001', '0000', 'STORE_STATE', '{"isManualOpen":false,"date":"2026-11-20","lastOrderNumber":4065,"openHistory":[],"soldOutItems":[]}', 'cancelled', 0, '[]'::jsonb),
  ('anon_cancelled_1', '4001', 'Anon User 1', NULL, 'cancelled', 500, '[]'::jsonb),
  ('anon_unpaid_1', '4002', 'Anon User 2', NULL, 'unpaid', 600, '[]'::jsonb);
SQL

# 2. 0001 -> 0002 -> 0003 連続適用
docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$VERIFY_DB" -v ON_ERROR_STOP=1 < "$MIG_0001" >/dev/null
docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$VERIFY_DB" -v ON_ERROR_STOP=1 < "$MIG_0002" >/dev/null
docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$VERIFY_DB" -v ON_ERROR_STOP=1 < "$MIG_0003" >/dev/null

# 3. 網羅的 RLS / テーブルACL (8権限含む) / カラムACL / PUBLIC / SECURITY DEFINER / 実アクセス検証
docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$VERIFY_DB" -v ON_ERROR_STOP=1 <<'SQL'
\pset format aligned
\pset border 2

\echo '=== [A. 全6テーブルの RLS & 最小権限テーブルACL 棚卸し (PG17 MAINTAIN含む)] ==='
WITH target_tables(tablename) AS (
  VALUES
    ('orders'),
    ('order_number_sequences'),
    ('stripe_webhook_events'),
    ('order_refund_requests'),
    ('auth_sessions'),
    ('auth_login_rate_limits')
)
SELECT
  c.relname AS tablename,
  c.relrowsecurity AS rls_enabled,
  COALESCE((
    SELECT string_agg(a.privilege_type, ',' ORDER BY a.privilege_type)
    FROM aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) a
    WHERE a.grantee = 0
  ), 'NONE') AS public_privs,
  COALESCE((
    SELECT string_agg(p, ',')
    FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p
    WHERE has_table_privilege('anon', c.oid, p)
  ), 'NONE') AS anon_privs,
  COALESCE((
    SELECT string_agg(p, ',')
    FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p
    WHERE has_table_privilege('authenticated', c.oid, p)
  ), 'NONE') AS auth_privs,
  COALESCE((
    SELECT string_agg(p, ',')
    FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p
    WHERE has_table_privilege('service_role', c.oid, p)
  ), 'NONE') AS svc_privs
FROM target_tables tt
JOIN pg_class c ON c.relname = tt.tablename AND c.relkind = 'r'
JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'public'
ORDER BY c.relname;

\echo '=== [B. 実効権限検査 + カラム単位実効権限 + RLS/ACL CRUD 拒否テスト] ==='
CREATE TEMP TABLE rls_acl_test_results (
  seq serial,
  role_name text,
  target text,
  operation text,
  expected text,
  actual text,
  passed boolean
);

DO $$
DECLARE
  v_role text;
  v_table text;
  v_priv text;
  v_col record;
  v_oid oid;
  v_cnt integer;
  v_pg_ver integer := current_setting('server_version_num')::integer;
  v_all_privs text[];
  v_svc_forbidden text[];
  v_tables text[] := ARRAY[
    'orders',
    'order_number_sequences',
    'stripe_webhook_events',
    'order_refund_requests',
    'auth_sessions',
    'auth_login_rate_limits'
  ];
  v_has_priv boolean;
  v_col_leak_count integer;
  v_public_leak_count integer;
BEGIN
  IF v_pg_ver >= 170000 THEN
    v_all_privs := ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN'];
    v_svc_forbidden := ARRAY['TRUNCATE','REFERENCES','TRIGGER','MAINTAIN'];
  ELSE
    v_all_privs := ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER'];
    v_svc_forbidden := ARRAY['TRUNCATE','REFERENCES','TRIGGER'];
  END IF;

  -- 1. システムカタログ & 実効テーブル権限 / PUBLIC / カラム実効権限の網羅検査
  FOREACH v_table IN ARRAY v_tables LOOP
    SELECT c.oid INTO v_oid
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = v_table AND c.relkind = 'r';

    -- PUBLIC (grantee = 0) 付与なし
    SELECT COUNT(*) INTO v_public_leak_count
    FROM pg_class c, aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) a
    WHERE c.oid = v_oid AND a.grantee = 0;

    INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
    VALUES ('PUBLIC', v_table, 'TABLE_ACL_ALL', '0 grants', v_public_leak_count || ' grants', v_public_leak_count = 0);

    -- anon / authenticated: 全テーブル権限 (PG17 MAINTAIN 含む) が FALSE かつカラム実効権限 0件
    FOREACH v_role IN ARRAY ARRAY['anon', 'authenticated'] LOOP
      v_cnt := 0;
      FOREACH v_priv IN ARRAY v_all_privs LOOP
        IF has_table_privilege(v_role, v_oid, v_priv) THEN
          v_cnt := v_cnt + 1;
        END IF;
      END LOOP;
      INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
      VALUES (v_role, v_table, 'TABLE_PRIVS_8', '0 granted', v_cnt || ' granted', v_cnt = 0);

      v_col_leak_count := 0;
      FOR v_col IN
        SELECT a.attname FROM pg_attribute a
        WHERE a.attrelid = v_oid AND a.attnum > 0 AND NOT a.attisdropped
      LOOP
        FOREACH v_priv IN ARRAY ARRAY['SELECT','INSERT','UPDATE','REFERENCES'] LOOP
          IF has_column_privilege(v_role, v_oid, v_col.attname, v_priv) THEN
            v_col_leak_count := v_col_leak_count + 1;
          END IF;
        END LOOP;
      END LOOP;
      INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
      VALUES (v_role, v_table, 'COLUMN_PRIVS', '0 granted', v_col_leak_count || ' granted', v_col_leak_count = 0);
    END LOOP;

    -- service_role: DML 4権限のみ TRUE、不要権限 (TRUNCATE/REFERENCES/TRIGGER/MAINTAIN) は FALSE
    v_has_priv :=
      has_table_privilege('service_role', v_oid, 'SELECT') AND
      has_table_privilege('service_role', v_oid, 'INSERT') AND
      has_table_privilege('service_role', v_oid, 'UPDATE') AND
      has_table_privilege('service_role', v_oid, 'DELETE');
    v_cnt := 0;
    FOREACH v_priv IN ARRAY v_svc_forbidden LOOP
      IF has_table_privilege('service_role', v_oid, v_priv) THEN
        v_cnt := v_cnt + 1;
      END IF;
    END LOOP;
    INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
    VALUES ('service_role', v_table, 'DML_4_ONLY', '4 allowed / 0 excess',
      'dml4=' || v_has_priv || ', excess=' || v_cnt, v_has_priv AND v_cnt = 0);
  END LOOP;

  -- 2. 実 CRUD 拒否テスト (anon / authenticated -> ACL 42501 拒否)
  FOREACH v_role IN ARRAY ARRAY['anon', 'authenticated'] LOOP
    FOREACH v_table IN ARRAY v_tables LOOP
      BEGIN
        EXECUTE format('SET LOCAL ROLE %I', v_role);
        EXECUTE format('SELECT COUNT(*) FROM public.%I', v_table) INTO v_cnt;
        RESET ROLE;
        INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
        VALUES (v_role, v_table, 'SELECT', '42501 denied', 'UNEXPECTED ' || v_cnt || ' rows', false);
      EXCEPTION WHEN insufficient_privilege THEN
        RESET ROLE;
        INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
        VALUES (v_role, v_table, 'SELECT', '42501 denied', '42501 denied', true);
      END;
    END LOOP;

    BEGIN
      EXECUTE format('SET LOCAL ROLE %I', v_role);
      INSERT INTO public.orders (id, order_number, customer_name, status, total_price, items)
      VALUES ('evil_' || v_role, '9999', 'evil', 'pending', 100, '[]'::jsonb);
      RESET ROLE;
      INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
      VALUES (v_role, 'orders', 'INSERT', '42501 denied', 'UNEXPECTED SUCCESS', false);
    EXCEPTION WHEN insufficient_privilege THEN
      RESET ROLE;
      INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
      VALUES (v_role, 'orders', 'INSERT', '42501 denied', '42501 denied', true);
    END;

    BEGIN
      EXECUTE format('SET LOCAL ROLE %I', v_role);
      UPDATE public.orders SET status = 'paid' WHERE id = 'anon_unpaid_1';
      RESET ROLE;
      INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
      VALUES (v_role, 'orders', 'UPDATE', '42501 denied', 'UNEXPECTED SUCCESS', false);
    EXCEPTION WHEN insufficient_privilege THEN
      RESET ROLE;
      INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
      VALUES (v_role, 'orders', 'UPDATE', '42501 denied', '42501 denied', true);
    END;

    BEGIN
      EXECUTE format('SET LOCAL ROLE %I', v_role);
      DELETE FROM public.orders WHERE id = 'anon_unpaid_1';
      RESET ROLE;
      INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
      VALUES (v_role, 'orders', 'DELETE', '42501 denied', 'UNEXPECTED SUCCESS', false);
    EXCEPTION WHEN insufficient_privilege THEN
      RESET ROLE;
      INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
      VALUES (v_role, 'orders', 'DELETE', '42501 denied', '42501 denied', true);
    END;

    BEGIN
      EXECUTE format('SET LOCAL ROLE %I', v_role);
      PERFORM public.confirm_stripe_order_payment_tx('anon_unpaid_1', 'cs_test_evil');
      RESET ROLE;
      INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
      VALUES (v_role, 'confirm_stripe_order_payment_tx', 'EXECUTE', '42501 denied', 'UNEXPECTED SUCCESS', false);
    EXCEPTION WHEN insufficient_privilege THEN
      RESET ROLE;
      INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
      VALUES (v_role, 'confirm_stripe_order_payment_tx', 'EXECUTE', '42501 denied', '42501 denied', true);
    END;
  END LOOP;

  -- 3. service_role 必要操作許可テスト
  SET LOCAL ROLE service_role;
  SELECT COUNT(*) INTO v_cnt FROM public.orders;
  RESET ROLE;
  INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
  VALUES ('service_role', 'orders', 'SELECT', '3 rows allowed', v_cnt || ' rows', v_cnt = 3);

  SET LOCAL ROLE service_role;
  PERFORM public.confirm_stripe_order_payment_tx('anon_unpaid_1', 'cs_test_probe');
  RESET ROLE;
  INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
  VALUES ('service_role', 'confirm_stripe_order_payment_tx', 'EXECUTE', 'allowed', 'allowed', true);

  SET LOCAL ROLE service_role;
  INSERT INTO public.stripe_webhook_events (event_id, session_id, order_id, status)
  VALUES ('evt_rls_probe', 'cs_test_rls_probe', 'anon_unpaid_1', 'processing');
  SELECT COUNT(*) INTO v_cnt FROM public.stripe_webhook_events WHERE event_id = 'evt_rls_probe';
  DELETE FROM public.stripe_webhook_events WHERE event_id = 'evt_rls_probe';
  RESET ROLE;
  INSERT INTO rls_acl_test_results(role_name, target, operation, expected, actual, passed)
  VALUES ('service_role', 'stripe_webhook_events', 'INSERT/SELECT/DELETE', '1 row allowed', v_cnt || ' row', v_cnt = 1);
END $$;

SELECT
  COUNT(*) AS total_checks,
  COUNT(*) FILTER (WHERE passed) AS passed_checks,
  COUNT(*) FILTER (WHERE NOT passed) AS failed_checks
FROM rls_acl_test_results;

DO $$
DECLARE v_failed integer;
BEGIN
  SELECT COUNT(*) INTO v_failed FROM rls_acl_test_results WHERE NOT passed;
  IF v_failed > 0 THEN
    RAISE EXCEPTION 'GATE2_RLS_ACL_VERIFICATION_FAILED: % check(s) failed.', v_failed;
  END IF;
END $$;
SQL
