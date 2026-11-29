-- =============================================================================
-- Phase 0 テーブルACL最小権限化マイグレーション
-- ファイル: supabase/migrations/0003_phase0_table_acl_least_privilege.sql
--
-- 目的:
-- - Phase 0 対象6テーブルのみ、PUBLIC / anon / authenticated から全テーブル権限
--   (SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER, PG17+ MAINTAIN)
--   を明示的に剥奪する。
-- - service_role にはアプリ稼働に必要な最小限の DML 4権限
--   (SELECT, INSERT, UPDATE, DELETE) のみを維持する。
-- - 対象外テーブル、Supabase 管理オブジェクト、pg_default_acl、RLS、RPC 権限、
--   テーブル構造、既存データは一切変更しない。
-- - 必須ロールまたは対象テーブルが欠落している場合、および COMMIT 前の実効権限検証で
--   期待値と異なる場合は RAISE EXCEPTION で失敗させ、トランザクション全体をロールバックする。
-- =============================================================================

BEGIN;

DO $$
DECLARE
  v_role TEXT;
  v_table TEXT;
  v_priv TEXT;
  v_col RECORD;
  v_rpc TEXT;
  v_oid OID;
  v_relacl aclitem[];
  v_relowner OID;
  v_rls_enabled BOOLEAN;
  v_pg_version INTEGER := current_setting('server_version_num')::INTEGER;
  v_target_tables TEXT[] := ARRAY[
    'orders',
    'order_number_sequences',
    'stripe_webhook_events',
    'order_refund_requests',
    'auth_sessions',
    'auth_login_rate_limits'
  ];
  v_required_roles TEXT[] := ARRAY['anon', 'authenticated', 'service_role'];
  v_all_table_privs TEXT[];
  v_svc_allowed_privs TEXT[] := ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE'];
  v_svc_forbidden_privs TEXT[];
  v_col_privs TEXT[] := ARRAY['SELECT', 'INSERT', 'UPDATE', 'REFERENCES'];
  v_expected_rpcs TEXT[] := ARRAY[
    'next_order_number',
    'confirm_stripe_order_payment_tx',
    'update_store_state_tx',
    'create_mobile_order_tx',
    'finalize_mobile_order_checkout_tx',
    'abort_mobile_order_checkout_tx',
    'record_cancelled_payment_discrepancy_tx',
    'update_refund_request_status_tx'
  ];
  v_has_public_priv BOOLEAN;
  v_rpc_row RECORD;
BEGIN
  -- ---------------------------------------------------------------------------
  -- 1. 事前存在チェック（必須ロール・対象6テーブルが1つでも欠けていれば即失敗）
  -- ---------------------------------------------------------------------------
  FOREACH v_role IN ARRAY v_required_roles LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_role) THEN
      RAISE EXCEPTION 'REQUIRED_ROLE_MISSING: role "%" does not exist. Aborting 0003 migration.', v_role;
    END IF;
  END LOOP;

  FOREACH v_table IN ARRAY v_target_tables LOOP
    IF to_regclass(format('public.%I', v_table)) IS NULL THEN
      RAISE EXCEPTION 'REQUIRED_TABLE_MISSING: table "public.%" does not exist. Aborting 0003 migration.', v_table;
    END IF;
  END LOOP;

  -- PostgreSQL 17+ では MAINTAIN 権限も検査対象に含める
  IF v_pg_version >= 170000 THEN
    v_all_table_privs := ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN'];
    v_svc_forbidden_privs := ARRAY['TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN'];
  ELSE
    v_all_table_privs := ARRAY['SELECT', 'INSERT', 'UPDATE', 'DELETE', 'TRUNCATE', 'REFERENCES', 'TRIGGER'];
    v_svc_forbidden_privs := ARRAY['TRUNCATE', 'REFERENCES', 'TRIGGER'];
  END IF;

  -- ---------------------------------------------------------------------------
  -- 2. 対象6テーブルのみの最小権限化（対象外テーブル・デフォルトACLは一切触れない）
  -- ---------------------------------------------------------------------------
  FOREACH v_table IN ARRAY v_target_tables LOOP
    EXECUTE format('REVOKE ALL ON TABLE public.%I FROM PUBLIC', v_table);
    EXECUTE format('REVOKE ALL ON TABLE public.%I FROM anon', v_table);
    EXECUTE format('REVOKE ALL ON TABLE public.%I FROM authenticated', v_table);
    EXECUTE format('REVOKE ALL ON TABLE public.%I FROM service_role', v_table);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.%I TO service_role', v_table);
  END LOOP;

  -- ---------------------------------------------------------------------------
  -- 3. COMMIT 前の厳格な自己検証（1件でも期待外なら RAISE EXCEPTION で全体ロールバック）
  --    ※ 想定外の継承権限・カラム権限等が残存した場合も対象外オブジェクトを自動変更せず失敗させる
  -- ---------------------------------------------------------------------------
  FOREACH v_table IN ARRAY v_target_tables LOOP
    SELECT c.oid, c.relacl, c.relowner, c.relrowsecurity
      INTO v_oid, v_relacl, v_relowner, v_rls_enabled
    FROM pg_class c
    JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relname = v_table AND c.relkind = 'r';

    -- 3-1. RLS 有効状態の維持確認
    IF NOT COALESCE(v_rls_enabled, FALSE) THEN
      RAISE EXCEPTION 'RLS_DISABLED_UNEXPECTED: RLS is not enabled on public.%.', v_table;
    END IF;

    -- 3-2. PUBLIC (grantee = 0) へのテーブル権限付与が 0件 であることを aclexplode で確認
    SELECT EXISTS (
      SELECT 1
      FROM aclexplode(COALESCE(v_relacl, acldefault('r', v_relowner))) a
      WHERE a.grantee = 0
    ) INTO v_has_public_priv;

    IF v_has_public_priv THEN
      RAISE EXCEPTION 'PUBLIC_TABLE_PRIVILEGE_REMAINS: PUBLIC still has privilege(s) on public.%.', v_table;
    END IF;

    -- 3-3. anon / authenticated の実効テーブル権限（ロール継承含む）が全権限で FALSE であることを確認
    FOREACH v_role IN ARRAY ARRAY['anon', 'authenticated'] LOOP
      FOREACH v_priv IN ARRAY v_all_table_privs LOOP
        IF has_table_privilege(v_role, v_oid, v_priv) THEN
          RAISE EXCEPTION 'UNEXPECTED_TABLE_PRIVILEGE: role "%" still holds effective % privilege on public.% (check role inheritance or explicit grants).',
            v_role, v_priv, v_table;
        END IF;
      END LOOP;
    END LOOP;

    -- 3-4. カラム単位の実効権限および PUBLIC カラム権限が anon / authenticated / PUBLIC に残っていないことを確認
    FOR v_col IN
      SELECT a.attname, a.attacl
      FROM pg_attribute a
      WHERE a.attrelid = v_oid AND a.attnum > 0 AND NOT a.attisdropped
    LOOP
      IF v_col.attacl IS NOT NULL AND EXISTS (
        SELECT 1 FROM aclexplode(v_col.attacl) acl WHERE acl.grantee = 0
      ) THEN
        RAISE EXCEPTION 'PUBLIC_COLUMN_PRIVILEGE_REMAINS: PUBLIC has column privilege on public.%.%.', v_table, v_col.attname;
      END IF;

      FOREACH v_role IN ARRAY ARRAY['anon', 'authenticated'] LOOP
        FOREACH v_priv IN ARRAY v_col_privs LOOP
          IF has_column_privilege(v_role, v_oid, v_col.attname, v_priv) THEN
            RAISE EXCEPTION 'UNEXPECTED_COLUMN_PRIVILEGE: role "%" still holds effective % privilege on public.%.%.',
              v_role, v_priv, v_table, v_col.attname;
          END IF;
        END LOOP;
      END LOOP;
    END LOOP;

    -- 3-5. service_role に必須 DML 4権限が揃い、不要権限が付与されていないことを確認
    FOREACH v_priv IN ARRAY v_svc_allowed_privs LOOP
      IF NOT has_table_privilege('service_role', v_oid, v_priv) THEN
        RAISE EXCEPTION 'SERVICE_ROLE_PRIVILEGE_MISSING: service_role lacks required % privilege on public.%.', v_priv, v_table;
      END IF;
    END LOOP;

    FOREACH v_priv IN ARRAY v_svc_forbidden_privs LOOP
      IF has_table_privilege('service_role', v_oid, v_priv) THEN
        RAISE EXCEPTION 'SERVICE_ROLE_EXCESS_PRIVILEGE: service_role unexpectedly holds % privilege on public.%.', v_priv, v_table;
      END IF;
    END LOOP;
  END LOOP;

  -- 3-6. 全8 RPC の既存実行権限・SECURITY DEFINER・search_path が維持されていることを確認
  FOREACH v_rpc IN ARRAY v_expected_rpcs LOOP
    SELECT
      p.oid,
      p.prosecdef,
      COALESCE(array_to_string(p.proconfig, ','), '') AS config,
      EXISTS (
        SELECT 1
        FROM aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
        WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE'
      ) AS public_exec,
      has_function_privilege('anon', p.oid, 'EXECUTE') AS anon_exec,
      has_function_privilege('authenticated', p.oid, 'EXECUTE') AS auth_exec,
      has_function_privilege('service_role', p.oid, 'EXECUTE') AS svc_exec
    INTO v_rpc_row
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname = v_rpc;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'REQUIRED_RPC_MISSING: function public.% does not exist.', v_rpc;
    END IF;

    IF NOT v_rpc_row.prosecdef
       OR v_rpc_row.config NOT LIKE '%search_path=public, pg_temp%'
       OR v_rpc_row.public_exec
       OR v_rpc_row.anon_exec
       OR v_rpc_row.auth_exec
       OR NOT v_rpc_row.svc_exec THEN
      RAISE EXCEPTION 'RPC_ACL_INVARIANT_VIOLATED: function public.% failed security invariant check (secdef=%, config=%, public=%, anon=%, auth=%, svc=%).',
        v_rpc, v_rpc_row.prosecdef, v_rpc_row.config, v_rpc_row.public_exec, v_rpc_row.anon_exec, v_rpc_row.auth_exec, v_rpc_row.svc_exec;
    END IF;
  END LOOP;
END $$;

COMMIT;
