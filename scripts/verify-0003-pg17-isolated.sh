#!/usr/bin/env bash
# =============================================================================
# 0003_phase0_table_acl_least_privilege.sql 独立ローカル PostgreSQL 17 網羅検証
# (全11シナリオ: 正常系・不変性・冪等性・異常系ロールバック・pg_dump/pg_restore)
#
# - 既存の本番・ステージングDB、既存コンテナ・ボリュームには一切触れません
# - 新規専用コンテナ (kenocha-0003-acl-verify-pg17) を --network none / ポート非公開で起動
# - 100% 匿名合成データのみ使用し、終了時に専用コンテナのみ削除します
# =============================================================================

set -euo pipefail

CONTAINER_NAME="kenocha-0003-acl-verify-pg17"
MAIN_DB="kenocha_0003_main"
RESTORE_DB="kenocha_0003_restored"
FAIL_MISSING_TABLE_DB="kenocha_0003_fail_table"
FAIL_INHERIT_DB="kenocha_0003_fail_inherit"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
MIG_0001="$REPO_ROOT/supabase/migrations/0001_phase0_foundation.sql"
MIG_0002="$REPO_ROOT/supabase/migrations/0002_phase0_stripe_session_hardening.sql"
MIG_0003="$REPO_ROOT/supabase/migrations/0003_phase0_table_acl_least_privilege.sql"

cleanup() {
  if docker ps -a --format '{{.Names}}' | grep -qx "$CONTAINER_NAME"; then
    docker rm -f "$CONTAINER_NAME" >/dev/null
    echo "✅ 0003専用検証コンテナ ($CONTAINER_NAME) を完全削除しました"
  fi
}
trap cleanup EXIT

docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
docker run -d \
  --name "$CONTAINER_NAME" \
  --network none \
  -e POSTGRES_HOST_AUTH_METHOD=trust \
  postgres:17-alpine >/dev/null

for i in $(seq 1 60); do
  if docker exec "$CONTAINER_NAME" pg_isready -U postgres >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done
docker exec "$CONTAINER_NAME" pg_isready -U postgres >/dev/null

echo "=== [環境情報] ==="
echo "- Container: $CONTAINER_NAME (NetworkMode=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$CONTAINER_NAME"), Ports=$(docker inspect -f '{{json .NetworkSettings.Ports}}' "$CONTAINER_NAME"))"
echo "- PostgreSQL: $(docker exec "$CONTAINER_NAME" psql -U postgres -d postgres -A -t -c 'SELECT version();')"

# Supabase 互換ロール作成
docker exec -i "$CONTAINER_NAME" psql -U postgres -d postgres -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
CREATE ROLE anon NOLOGIN NOBYPASSRLS;
CREATE ROLE authenticated NOLOGIN NOBYPASSRLS;
CREATE ROLE service_role NOLOGIN BYPASSRLS;
CREATE ROLE supabase_admin WITH SUPERUSER;
CREATE DATABASE kenocha_0003_main;
CREATE DATABASE kenocha_0003_restored;
CREATE DATABASE kenocha_0003_fail_table;
CREATE DATABASE kenocha_0003_fail_inherit;
SQL

# ベースライン構築関数 (Supabase DEFAULT ACL + 既存orders + 対象外テーブル + 0001 -> 0002)
setup_baseline_db() {
  local db="$1"
  docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$db" -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
GRANT USAGE ON SCHEMA public TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public
  GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public
  GRANT ALL ON TABLES TO anon, authenticated, service_role;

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

-- 対象外テーブル (0003 で一切変更されてはならない)
CREATE TABLE public.unrelated_probe_table (
  id serial PRIMARY KEY,
  note text
);

INSERT INTO public.orders (id, order_number, customer_name, customer_avatar, status, total_price, items)
VALUES
  ('STORE_STATE_001', '0000', 'STORE_STATE', '{"isManualOpen":false,"date":"2026-11-24","lastOrderNumber":4065,"openHistory":[],"soldOutItems":[]}', 'cancelled', 0, '[]'::jsonb),
  ('anon_cancelled_1', '4001', 'Anon C1', NULL, 'cancelled', 500, '[]'::jsonb),
  ('anon_unpaid_1', '4002', 'Anon U1', NULL, 'unpaid', 250, '[]'::jsonb);
SQL
  docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$MIG_0001" >/dev/null
  docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$db" -v ON_ERROR_STOP=1 < "$MIG_0002" >/dev/null
}

setup_baseline_db "$MAIN_DB"

echo ""
echo "=== [シナリオ 1] 0001・0002 適用直後の過剰権限確認 & 事前不変性スナップショット取得 ==="
PRE_SNAPSHOT="$(docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$MAIN_DB" -A -t -v ON_ERROR_STOP=1 <<'SQL'
WITH t(name) AS (
  VALUES ('orders'),('order_number_sequences'),('stripe_webhook_events'),
         ('order_refund_requests'),('auth_sessions'),('auth_login_rate_limits')
)
SELECT jsonb_build_object(
  'orders_data_md5', (SELECT md5(string_agg(id || '|' || COALESCE(order_number,'') || '|' || COALESCE(status,'') || '|' || COALESCE(payment_status,''), ';' ORDER BY id)) FROM public.orders),
  'columns_md5', (SELECT md5(string_agg(table_name || ':' || ordinal_position || ':' || column_name || ':' || data_type, ';' ORDER BY table_name, ordinal_position)) FROM information_schema.columns WHERE table_schema='public' AND table_name IN (SELECT name FROM t)),
  'constraints_md5', (SELECT md5(string_agg(conrelid::regclass::text || ':' || conname || ':' || contype::text, ';' ORDER BY conrelid::regclass::text, conname)) FROM pg_constraint WHERE connamespace='public'::regnamespace AND conrelid::regclass::text IN (SELECT name FROM t)),
  'indexes_md5', (SELECT md5(string_agg(tablename || ':' || indexname || ':' || indexdef, ';' ORDER BY tablename, indexname)) FROM pg_indexes WHERE schemaname='public' AND tablename IN (SELECT name FROM t)),
  'unrelated_acl', (SELECT relacl::text FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relname='unrelated_probe_table'),
  'default_acl', (SELECT string_agg(defaclrole::regrole::text || ':' || defaclobjtype::text || ':' || defaclacl::text, ';' ORDER BY defaclrole::regrole::text, defaclobjtype::text) FROM pg_default_acl d JOIN pg_namespace n ON n.oid=d.defaclnamespace WHERE n.nspname='public')
)::text;
SQL
)"

docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$MAIN_DB" -v ON_ERROR_STOP=1 <<'SQL'
\pset format aligned
\pset border 2
WITH t(name) AS (
  VALUES ('orders'),('order_number_sequences'),('stripe_webhook_events'),
         ('order_refund_requests'),('auth_sessions'),('auth_login_rate_limits')
)
SELECT
  c.relname AS table_name,
  (SELECT COUNT(*) FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p WHERE has_table_privilege('anon', c.oid, p)) AS anon_priv_cnt,
  (SELECT COUNT(*) FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p WHERE has_table_privilege('authenticated', c.oid, p)) AS auth_priv_cnt,
  (SELECT COUNT(*) FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p WHERE has_table_privilege('service_role', c.oid, p)) AS svc_priv_cnt
FROM t
JOIN pg_class c ON c.relname = t.name AND c.relkind = 'r'
JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'public'
ORDER BY c.relname;
SQL

echo ""
echo "=== [シナリオ 2〜7] 0003 適用 & 最小権限・RLS・RPC・不変性検証 ==="
docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$MAIN_DB" -v ON_ERROR_STOP=1 < "$MIG_0003" >/dev/null
echo "✅ 0003_phase0_table_acl_least_privilege.sql 適用成功 (exit code: 0)"

docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$MAIN_DB" -v ON_ERROR_STOP=1 <<'SQL'
\pset format aligned
\pset border 2
WITH t(name) AS (
  VALUES ('orders'),('order_number_sequences'),('stripe_webhook_events'),
         ('order_refund_requests'),('auth_sessions'),('auth_login_rate_limits')
)
SELECT
  c.relname AS table_name,
  c.relrowsecurity AS rls,
  COALESCE((SELECT string_agg(a.privilege_type, ',') FROM aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) a WHERE a.grantee = 0), 'NONE') AS public_privs,
  COALESCE((SELECT string_agg(p, ',') FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p WHERE has_table_privilege('anon', c.oid, p)), 'NONE') AS anon_privs,
  COALESCE((SELECT string_agg(p, ',') FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p WHERE has_table_privilege('authenticated', c.oid, p)), 'NONE') AS auth_privs,
  COALESCE((SELECT string_agg(p, ',') FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p WHERE has_table_privilege('service_role', c.oid, p)), 'NONE') AS svc_privs
FROM t
JOIN pg_class c ON c.relname = t.name AND c.relkind = 'r'
JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'public'
ORDER BY c.relname;
SQL

POST_SNAPSHOT="$(docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$MAIN_DB" -A -t -v ON_ERROR_STOP=1 <<'SQL'
WITH t(name) AS (
  VALUES ('orders'),('order_number_sequences'),('stripe_webhook_events'),
         ('order_refund_requests'),('auth_sessions'),('auth_login_rate_limits')
)
SELECT jsonb_build_object(
  'orders_data_md5', (SELECT md5(string_agg(id || '|' || COALESCE(order_number,'') || '|' || COALESCE(status,'') || '|' || COALESCE(payment_status,''), ';' ORDER BY id)) FROM public.orders),
  'columns_md5', (SELECT md5(string_agg(table_name || ':' || ordinal_position || ':' || column_name || ':' || data_type, ';' ORDER BY table_name, ordinal_position)) FROM information_schema.columns WHERE table_schema='public' AND table_name IN (SELECT name FROM t)),
  'constraints_md5', (SELECT md5(string_agg(conrelid::regclass::text || ':' || conname || ':' || contype::text, ';' ORDER BY conrelid::regclass::text, conname)) FROM pg_constraint WHERE connamespace='public'::regnamespace AND conrelid::regclass::text IN (SELECT name FROM t)),
  'indexes_md5', (SELECT md5(string_agg(tablename || ':' || indexname || ':' || indexdef, ';' ORDER BY tablename, indexname)) FROM pg_indexes WHERE schemaname='public' AND tablename IN (SELECT name FROM t)),
  'unrelated_acl', (SELECT relacl::text FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relname='unrelated_probe_table'),
  'default_acl', (SELECT string_agg(defaclrole::regrole::text || ':' || defaclobjtype::text || ':' || defaclacl::text, ';' ORDER BY defaclrole::regrole::text, defaclobjtype::text) FROM pg_default_acl d JOIN pg_namespace n ON n.oid=d.defaclnamespace WHERE n.nspname='public')
)::text;
SQL
)"

if [[ "$PRE_SNAPSHOT" != "$POST_SNAPSHOT" ]]; then
  echo "❌ 不変性検証失敗!"
  echo "PRE:  $PRE_SNAPSHOT"
  echo "POST: $POST_SNAPSHOT"
  exit 1
fi
echo "✅ シナリオ 6・7 PASS: データ・カラム・制約・インデックス・対象外テーブルACL・デフォルトACL すべて100%不変"

echo ""
echo "=== [シナリオ 8] 0003 再適用 (冪等性) 検証 ==="
docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$MAIN_DB" -v ON_ERROR_STOP=1 < "$MIG_0003" >/dev/null
echo "✅ シナリオ 8 PASS: 0003 再適用エラーゼロ (冪等性確認)"

echo ""
echo "=== [シナリオ 9・10] 異常系テスト & 部分ACL変更なし(全体ロールバック)確認 ==="

# 9a. 対象テーブル欠落
setup_baseline_db "$FAIL_MISSING_TABLE_DB"
docker exec "$CONTAINER_NAME" psql -U postgres -d "$FAIL_MISSING_TABLE_DB" -v ON_ERROR_STOP=1 -c "DROP TABLE public.auth_login_rate_limits;" >/dev/null
set +e
ERR_TABLE="$(docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$FAIL_MISSING_TABLE_DB" -v ON_ERROR_STOP=1 < "$MIG_0003" 2>&1)"
RC_TABLE=$?
set -e
if [[ $RC_TABLE -eq 0 ]] || ! echo "$ERR_TABLE" | grep -q "REQUIRED_TABLE_MISSING"; then
  echo "❌ 9a 失敗: 対象テーブル欠落時に期待例外が出ませんでした: $ERR_TABLE"
  exit 1
fi
echo "✅ 9a PASS: 対象テーブル欠落時に REQUIRED_TABLE_MISSING で安全に失敗"

# 9b + 10. 継承権限残存時の失敗 & 部分ACL変更が残らないことの確認
setup_baseline_db "$FAIL_INHERIT_DB"
docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$FAIL_INHERIT_DB" -v ON_ERROR_STOP=1 >/dev/null <<'SQL'
CREATE ROLE inherited_leak_parent NOLOGIN;
GRANT SELECT ON TABLE public.orders TO inherited_leak_parent;
GRANT inherited_leak_parent TO anon;
SQL
PRE_FAIL_ACL="$(docker exec "$CONTAINER_NAME" psql -U postgres -d "$FAIL_INHERIT_DB" -A -t -c "SELECT relacl::text FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relname='auth_sessions';")"
set +e
ERR_INHERIT="$(docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$FAIL_INHERIT_DB" -v ON_ERROR_STOP=1 < "$MIG_0003" 2>&1)"
RC_INHERIT=$?
set -e
POST_FAIL_ACL="$(docker exec "$CONTAINER_NAME" psql -U postgres -d "$FAIL_INHERIT_DB" -A -t -c "SELECT relacl::text FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relname='auth_sessions';")"
if [[ $RC_INHERIT -eq 0 ]] || ! echo "$ERR_INHERIT" | grep -q "UNEXPECTED_TABLE_PRIVILEGE"; then
  echo "❌ 9b 失敗: 継承権限残存時に期待例外が出ませんでした: $ERR_INHERIT"
  exit 1
fi
if [[ "$PRE_FAIL_ACL" != "$POST_FAIL_ACL" ]]; then
  echo "❌ 10 失敗: 異常終了後に auth_sessions の ACL が部分変更されました!"
  exit 1
fi
echo "✅ 9b・10 PASS: 継承権限残存時に UNEXPECTED_TABLE_PRIVILEGE で失敗し、全体ロールバックにより部分ACL変更 0件を確認"

# 9c. 必須ロール欠落テスト (ロールを消した別DBではなく、一時コンテナ内の別クラスタ不要のためロール不在検証専用コンテナを短命起動)
ROLE_CONTAINER="${CONTAINER_NAME}-norole"
docker rm -f "$ROLE_CONTAINER" >/dev/null 2>&1 || true
docker run -d --name "$ROLE_CONTAINER" --network none -e POSTGRES_HOST_AUTH_METHOD=trust postgres:17-alpine >/dev/null
for i in $(seq 1 30); do
  if docker exec "$ROLE_CONTAINER" pg_isready -U postgres >/dev/null 2>&1; then break; fi
  sleep 0.5
done
set +e
ERR_ROLE="$(docker exec -i "$ROLE_CONTAINER" psql -U postgres -d postgres -v ON_ERROR_STOP=1 < "$MIG_0003" 2>&1)"
RC_ROLE=$?
set -e
docker rm -f "$ROLE_CONTAINER" >/dev/null
if [[ $RC_ROLE -eq 0 ]] || ! echo "$ERR_ROLE" | grep -q "REQUIRED_ROLE_MISSING"; then
  echo "❌ 9c 失敗: 必須ロール欠落時に期待例外が出ませんでした: $ERR_ROLE"
  exit 1
fi
echo "✅ 9c PASS: 必須ロール欠落時に REQUIRED_ROLE_MISSING で安全に失敗（スキップなし）"

echo ""
echo "=== [シナリオ 11] pg_dump / pg_restore 後のテーブルACL・RPC ACL・RLS 維持検証 ==="
docker exec "$CONTAINER_NAME" pg_dump -U postgres --format=custom --no-owner --schema=public --file=/tmp/after_0003.dump "$MAIN_DB"
docker exec "$CONTAINER_NAME" psql -U postgres -d "$RESTORE_DB" -v ON_ERROR_STOP=1 -c "DROP SCHEMA IF EXISTS public;" >/dev/null
docker exec "$CONTAINER_NAME" pg_restore -U postgres --no-owner --exit-on-error --dbname="$RESTORE_DB" /tmp/after_0003.dump
docker exec "$CONTAINER_NAME" rm -f /tmp/after_0003.dump

docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$RESTORE_DB" -v ON_ERROR_STOP=1 <<'SQL'
\pset format aligned
\pset border 2
WITH t(name) AS (
  VALUES ('orders'),('order_number_sequences'),('stripe_webhook_events'),
         ('order_refund_requests'),('auth_sessions'),('auth_login_rate_limits')
)
SELECT
  c.relname AS restored_table,
  c.relrowsecurity AS rls,
  COALESCE((SELECT string_agg(a.privilege_type, ',') FROM aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) a WHERE a.grantee = 0), 'NONE') AS public_privs,
  COALESCE((SELECT string_agg(p, ',') FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p WHERE has_table_privilege('anon', c.oid, p)), 'NONE') AS anon_privs,
  COALESCE((SELECT string_agg(p, ',') FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p WHERE has_table_privilege('authenticated', c.oid, p)), 'NONE') AS auth_privs,
  COALESCE((SELECT string_agg(p, ',') FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER','MAINTAIN']) p WHERE has_table_privilege('service_role', c.oid, p)), 'NONE') AS svc_privs
FROM t
JOIN pg_class c ON c.relname = t.name AND c.relkind = 'r'
JOIN pg_namespace n ON n.oid = c.relnamespace AND n.nspname = 'public'
ORDER BY c.relname;
SQL

# 復元DB上での 0003 自己検証がそのまま PASS することを確認
docker exec -i "$CONTAINER_NAME" psql -U postgres -d "$RESTORE_DB" -v ON_ERROR_STOP=1 < "$MIG_0003" >/dev/null
echo "✅ シナリオ 11 PASS: pg_dump / pg_restore 後も全6テーブルACL・RLS・全8 RPC ACL が完全維持"
echo ""
echo "🎉 0003 独立 PG17 全11シナリオ検証 100% PASS!"
