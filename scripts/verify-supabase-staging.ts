/**
 * ステージング環境 (kenocha-staging) Supabase PostgREST 接続・OpenAPI公開状況 完全読み取り専用検証スクリプト
 *
 * 厳格なセキュリティ・非破壊原則:
 * 1. 秘密鍵 (SUPABASE_SECRET_KEY) やパスワード、実顧客情報を画面・ログ・ファイルに一切出力しない
 * 2. 本番プロジェクト (liyjwvgtavfjiohwryox) のURLが設定されている場合は即時停止 (Fail-Fast)
 * 3. デフォルト実行経路は完全読み取り専用 (GET / HEAD のみ) とし、以下を一切行わない:
 *    - 全8個のRPCに対する service_role / anon / authenticated での実呼び出し (POST /rest/v1/rpc/*)
 *    - 一時 Auth ユーザーの作成・サインイン・削除 (auth.admin.*)
 *    - 業務テーブルへの書き込み (INSERT / UPDATE / DELETE)
 *    - Stripe API 呼び出し
 * 4. PostgREST OpenAPI GET (/rest/v1/) によるスキーマ公開状況と、PostgreSQL 実DB実行権限 (ACL 42501) を厳密に区別する
 *    - 実際のDB実行権限は既存の読み取り専用SQL監査 (Phase A-3) およびローカル独立PostgreSQL検証で確認する
 * 5. 検証前後のスナップショット比較は対象3項目 (orders件数 / STORE_STATE_001 / kenocha_main採番シーケンス) に限定して明記し、
 *    count=null 等の取得不確定状態や不一致は必ず失敗 (exit code 1) とする
 */

import { normalizeSupabaseUrlForGuard, validateEnvironmentSafety } from '../src/lib/envGuard.ts';
import { createClient } from '@supabase/supabase-js';

export const RPC_NAMES = [
  'next_order_number',
  'confirm_stripe_order_payment_tx',
  'update_store_state_tx',
  'create_mobile_order_tx',
  'finalize_mobile_order_checkout_tx',
  'abort_mobile_order_checkout_tx',
  'record_cancelled_payment_discrepancy_tx',
  'update_refund_request_status_tx',
] as const;

export type RpcName = (typeof RPC_NAMES)[number];

/**
 * 全8個のRPCは本スクリプトにおいて service_role / anon / authenticated いずれによる実呼び出し (POST) も禁止し、
 * PostgREST OpenAPI スキーマ (GET /rest/v1/) による読み取り専用確認のみに限定する。
 */
export const READ_ONLY_SCHEMA_ONLY_SERVICE_ROLE_RPCS: ReadonlySet<RpcName> = new Set(RPC_NAMES);

const PROBE_STORE_KEY = '__probe_acl_test__';

export type CheckStatus = 'PASS' | 'FAIL' | 'SKIPPED';

export type RpcDenyClassification =
  | 'ACL_DENIED_42501'
  | 'AUTH_ERROR_PGRST301'
  | 'SCHEMA_NOT_EXPOSED_PGRST202'
  | 'OTHER_ERROR';

export interface RpcVerificationResult {
  rpcName: RpcName;
  serviceRoleMode: 'openapi_schema_readonly';
  serviceRoleSchemaStatus: 'PASS' | 'FAIL';
  anonSchemaStatus: 'PASS' | 'FAIL';
  authenticatedCheckStatus: 'SKIPPED';
  dbExecuteAclVerified: false;
  overallStatus: CheckStatus;
}

export interface VerificationSnapshot {
  orderCount: number | null;
  storeState: unknown;
  seqData: unknown;
}

export type OverallVerificationStatus = 'PASS' | 'PARTIAL_PASS_WITH_SKIPPED' | 'FAIL';

export interface StagingVerificationSummary {
  supabaseUrl: string;
  isNewFormat: boolean;
  overallStatus: OverallVerificationStatus;
  passCount: number;
  failCount: number;
  skippedCount: number;
  dbExecuteAclVerified: false;
  comparedTargets: readonly string[];
  rpcResults: RpcVerificationResult[];
}

export interface ReadOnlySupabaseQueryResult<T = unknown> {
  data?: T;
  count?: number | null;
  error: { code?: string; message?: string } | null;
}

export interface ReadOnlySupabaseClientLike {
  from: (table: string) => {
    select: (
      columns: string,
      options?: { count?: 'exact'; head?: boolean }
    ) => {
      limit: (n: number) => PromiseLike<ReadOnlySupabaseQueryResult>;
      eq: (
        column: string,
        value: string
      ) => {
        single: () => PromiseLike<ReadOnlySupabaseQueryResult>;
        order: (
          orderColumn: string,
          opts?: { ascending?: boolean }
        ) => PromiseLike<ReadOnlySupabaseQueryResult>;
      } & PromiseLike<ReadOnlySupabaseQueryResult>;
    } & PromiseLike<ReadOnlySupabaseQueryResult>;
  };
}

export interface VerifyStagingDependencies {
  fetchImpl?: typeof fetch;
  createReadOnlyClient?: (url: string, key: string) => ReadOnlySupabaseClientLike;
}

/**
 * ステージング読み取り専用検証では、すべてのロール・すべてのRPCに対して
 * RPC実呼び出し (POST /rest/v1/rpc/*) を禁止するガード。
 */
export function assertNoMutatingServiceRoleProbe(
  rpcName: RpcName,
  role: 'service_role' | 'anon' | 'authenticated'
): void {
  if (READ_ONLY_SCHEMA_ONLY_SERVICE_ROLE_RPCS.has(rpcName)) {
    throw new Error(
      `MUTATING_PROBE_FORBIDDEN: Invoking ${rpcName} as ${role} via RPC POST is forbidden in read-only verify:staging. Use OpenAPI GET and read-only SQL audit instead.`
    );
  }
}

/**
 * PostgREST / PostgreSQL のエラーコードを厳密に分類する。
 * PGRST301 (JWT/認証エラー) を PostgreSQL ACL 拒否 (42501) と絶対に同一視しない。
 */
export function classifyRpcDenyOutcome(
  errorCode: string | null | undefined,
  errorMessage?: string | null
): RpcDenyClassification {
  if (errorCode === '42501') {
    return 'ACL_DENIED_42501';
  }
  if (errorCode === 'PGRST301') {
    return 'AUTH_ERROR_PGRST301';
  }
  if (errorCode === 'PGRST202') {
    return 'SCHEMA_NOT_EXPOSED_PGRST202';
  }
  if (!errorCode && errorMessage && /permission denied/i.test(errorMessage)) {
    return 'OTHER_ERROR';
  }
  return 'OTHER_ERROR';
}

/**
 * PostgreSQL ACL 42501 による拒否であるかのみを判定する（PGRST301 等の認証エラーは false）。
 */
export function isStrictPostgresAclDenied(
  errorCode: string | null | undefined,
  errorMessage?: string | null
): boolean {
  return classifyRpcDenyOutcome(errorCode, errorMessage) === 'ACL_DENIED_42501';
}

/**
 * 検証結果リストから PASS / FAIL / SKIPPED の集計と全体ステータスを厳密に算出する。
 * SKIPPED が 1 件でも含まれる場合は 'PASS' とせず 'PARTIAL_PASS_WITH_SKIPPED' を返す。
 */
export function evaluateOverallVerificationStatus(
  statuses: readonly CheckStatus[]
): {
  overallStatus: OverallVerificationStatus;
  passCount: number;
  failCount: number;
  skippedCount: number;
} {
  let passCount = 0;
  let failCount = 0;
  let skippedCount = 0;

  for (const status of statuses) {
    if (status === 'PASS') passCount += 1;
    else if (status === 'FAIL') failCount += 1;
    else skippedCount += 1;
  }

  if (failCount > 0) {
    return { overallStatus: 'FAIL', passCount, failCount, skippedCount };
  }
  if (skippedCount > 0) {
    return { overallStatus: 'PARTIAL_PASS_WITH_SKIPPED', passCount, failCount, skippedCount };
  }
  return { overallStatus: 'PASS', passCount, failCount, skippedCount };
}

/**
 * 本番 Supabase 接続を禁止し、ステージング専用環境であることを厳密に検証する。
 */
export function assertStagingVerificationEnv(env: Record<string, string | undefined>) {
  const safety = validateEnvironmentSafety(env);
  if (!safety.safe) {
    throw new Error(`Environment safety validation failed: ${safety.errors.join('; ')}`);
  }

  if (env.APP_ENV !== 'staging') {
    throw new Error('CRITICAL: verify:staging can ONLY be executed when APP_ENV=staging. Execution halted.');
  }

  const knownProductionRef = 'liyjwvgtavfjiohwryox';
  const rawUrl = env.SUPABASE_URL || '';
  if (
    rawUrl.includes(knownProductionRef) ||
    (env.PRODUCTION_SUPABASE_PROJECT_REF && rawUrl.includes(env.PRODUCTION_SUPABASE_PROJECT_REF))
  ) {
    throw new Error('CRITICAL: Attempted to run verify:staging against PRODUCTION database. Execution blocked.');
  }
  if (!rawUrl.includes('zqcniawwhtnfcxkkwauu')) {
    throw new Error(
      'CRITICAL: verify:staging target URL does not match dedicated staging ref (zqcniawwhtnfcxkkwauu). Execution blocked.'
    );
  }

  const publishableKey = env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
  if (!publishableKey || !publishableKey.startsWith('sb_publishable_')) {
    throw new Error(
      'CRITICAL_CONFIG_ERROR: NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY is required and must start with sb_publishable_. Fallback detection is disabled.'
    );
  }

  const stripeSecretKey = env.STRIPE_SECRET_KEY;
  if (!stripeSecretKey || !stripeSecretKey.startsWith('sk_test_')) {
    throw new Error('CRITICAL_CONFIG_ERROR: STRIPE_SECRET_KEY must start with sk_test_ in staging.');
  }

  const stripePublishableKey = env.NEXT_PUBLIC_STRIPE_PUBLISHABLE_KEY;
  if (!stripePublishableKey || !stripePublishableKey.startsWith('pk_test_')) {
    throw new Error(
      'CRITICAL_CONFIG_ERROR: NEXT_PUBLIC_STRIPE_PUBLISHABLE_KEY must start with pk_test_. Supabase keys cannot be used here.'
    );
  }

  return {
    supabaseUrl: normalizeSupabaseUrlForGuard(rawUrl),
    secretKey: env.SUPABASE_SECRET_KEY!,
    publishableKey,
    stripeSecretKey,
    stripePublishableKey,
  };
}

/**
 * スナップショットの必須項目が確定取得できていることを検証する。
 * count=null や null/undefined データ等の不確定状態を 0 件や正常値として扱わない。
 */
export function assertValidSnapshot(
  snapshot: VerificationSnapshot,
  phase: 'pre' | 'post'
): void {
  if (
    typeof snapshot.orderCount !== 'number' ||
    !Number.isInteger(snapshot.orderCount) ||
    snapshot.orderCount < 0
  ) {
    throw new Error(
      `SNAPSHOT_INCOMPLETE: ${phase}-verification orderCount is indeterminate (null or invalid).`
    );
  }
  if (snapshot.storeState === null || snapshot.storeState === undefined) {
    throw new Error(
      `SNAPSHOT_INCOMPLETE: ${phase}-verification STORE_STATE_001 row is missing or indeterminate.`
    );
  }
  if (!Array.isArray(snapshot.seqData)) {
    throw new Error(
      `SNAPSHOT_INCOMPLETE: ${phase}-verification order_number_sequences data is indeterminate.`
    );
  }
}

/**
 * 検証前後のスナップショット完全一致を厳格に判定する。
 * 取得不確定状態 (null等) または storeStateMatch=false / orderCountMatch=false / seqMatch=false の
 * いずれかが発生した場合は必ず例外を送出し、絶対に成功扱いしない。
 */
export function assertPostVerificationSnapshotsMatch(
  pre: VerificationSnapshot,
  post: VerificationSnapshot
): void {
  assertValidSnapshot(pre, 'pre');
  assertValidSnapshot(post, 'post');

  const isOrderCountMatch = pre.orderCount === post.orderCount;
  const isStoreStateMatch = JSON.stringify(pre.storeState) === JSON.stringify(post.storeState);
  const isSeqMatch = JSON.stringify(pre.seqData) === JSON.stringify(post.seqData);

  if (!isOrderCountMatch || !isStoreStateMatch || !isSeqMatch) {
    throw new Error(
      `CRITICAL_SIDE_EFFECT_DETECTED: Compared snapshot targets changed during verification! (orderCountMatch=${isOrderCountMatch}, storeStateMatch=${isStoreStateMatch}, seqMatch=${isSeqMatch})`
    );
  }
}

const SAFE_ERROR_CODES: ReadonlySet<string> = new Set([
  'SDK_REQUEST_REDIRECT_BLOCKED',
  'SDK_REQUEST_HOST_BLOCKED',
  'OPENAPI_SCHEMA_REDIRECT_BLOCKED',
  'OPENAPI_SCHEMA_FETCH_FAILED',
  'OPENAPI_SCHEMA_INVALID_JSON',
  'OPENAPI_SCHEMA_INVALID_DOCUMENT',
  'OPENAPI_SCHEMA_INVALID_PATHS',
  'ORDERS_CONNECT_FAILED',
  'PRE_SNAPSHOT_ORDERS_COUNT_FAILED',
  'PRE_SNAPSHOT_STORE_STATE_FAILED',
  'PRE_SNAPSHOT_SEQUENCE_FAILED',
  'POST_CHECK_PROBE_ORDERS_FAILED',
  'POST_CHECK_PROBE_SEQUENCES_FAILED',
  'POST_SNAPSHOT_ORDERS_COUNT_FAILED',
  'POST_SNAPSHOT_STORE_STATE_FAILED',
  'POST_SNAPSHOT_SEQUENCE_FAILED',
  'SNAPSHOT_INCOMPLETE',
  'CRITICAL_SIDE_EFFECT_DETECTED',
  'OPENAPI_SCHEMA_VERIFICATION_FAILED',
  'MUTATING_PROBE_FORBIDDEN',
  'CRITICAL_CONFIG_ERROR',
  'CRITICAL',
]);

const KNOWN_EXTERNAL_ERROR_CODES: ReadonlySet<string> = new Set([
  '42501',
  'PGRST301',
  'PGRST202',
  'PGRST116',
  '23505',
  'P0001',
]);

/**
 * 例外から既知の安全な固定エラーコードのみを抽出する。
 * 未知の例外や任意のエラーメッセージ（秘密情報・URL等を含みうる）は常に UNKNOWN_ERROR へ置換する。
 */
export function resolveSafeErrorCode(err: unknown): string {
  if (!(err instanceof Error) || typeof err.message !== 'string') {
    return 'UNKNOWN_ERROR';
  }
  const candidate = err.message.split(':')[0].trim();
  return SAFE_ERROR_CODES.has(candidate) ? candidate : 'UNKNOWN_ERROR';
}

/**
 * 外部APIから返された error.code を既知の許可リストで検証し、未検証文字列の出力を防止する。
 */
export function formatSafeErrorCode(error: { code?: string } | null | undefined): string {
  if (typeof error?.code === 'string' && KNOWN_EXTERNAL_ERROR_CODES.has(error.code)) {
    return `code=${error.code}`;
  }
  return 'code=EXTERNAL_ERROR';
}

/**
 * PostgREST OpenAPI スキーマ (GET /rest/v1/) から指定ロールに公開されている RPC パス一覧を読み取り専用で取得する。
 * - 外部ホストへのリダイレクトを禁止する (redirect: 'manual' かつ 3xx 拒否)
 * - JSON解析・OpenAPI文書形式・paths の非nullオブジェクト性を厳密に検証し、異常レスポンスを空pathsへフォールバックしない
 */
export async function fetchExposedRpcPaths(
  supabaseUrl: string,
  apiKey: string,
  roleLabel: 'service_role' | 'anon',
  fetchImpl: typeof fetch = fetch
): Promise<Set<string>> {
  const res = await fetchImpl(`${supabaseUrl}/rest/v1/`, {
    method: 'GET',
    redirect: 'manual',
    headers: {
      apikey: apiKey,
      Authorization: `Bearer ${apiKey}`,
      Accept: 'application/openapi+json',
    },
  });
  if (res.status >= 300 && res.status < 400) {
    throw new Error(`OPENAPI_SCHEMA_REDIRECT_BLOCKED: role=${roleLabel} status=${res.status}`);
  }
  if (!res.ok) {
    throw new Error(`OPENAPI_SCHEMA_FETCH_FAILED: role=${roleLabel} status=${res.status}`);
  }

  let parsed: unknown;
  try {
    parsed = await res.json();
  } catch {
    throw new Error(`OPENAPI_SCHEMA_INVALID_JSON: role=${roleLabel}`);
  }

  if (typeof parsed !== 'object' || parsed === null || Array.isArray(parsed)) {
    throw new Error(`OPENAPI_SCHEMA_INVALID_DOCUMENT: role=${roleLabel}`);
  }

  const doc = parsed as Record<string, unknown>;
  const hasOpenApiVersion = typeof doc.openapi === 'string' || typeof doc.swagger === 'string';
  if (!hasOpenApiVersion) {
    throw new Error(`OPENAPI_SCHEMA_INVALID_DOCUMENT: role=${roleLabel}`);
  }

  const paths = doc.paths;
  if (typeof paths !== 'object' || paths === null || Array.isArray(paths)) {
    throw new Error(`OPENAPI_SCHEMA_INVALID_PATHS: role=${roleLabel}`);
  }

  return new Set(Object.keys(paths as Record<string, unknown>));
}

/**
 * 後方互換エイリアス: service_role の OpenAPI GET (/rest/v1/) で公開されている RPC パス一覧を取得する。
 */
export async function fetchServiceRoleExposedRpcPaths(
  supabaseUrl: string,
  secretKey: string,
  fetchImpl: typeof fetch = fetch
): Promise<Set<string>> {
  return fetchExposedRpcPaths(supabaseUrl, secretKey, 'service_role', fetchImpl);
}

/**
 * Supabase SDK 専用の fetch ラッパー。
 * - 許可されたステージング Supabase オリジン (HTTPS) 以外への送信を送信前に遮断する
 * - redirect: 'manual' を強制し、3xx リダイレクトによる外部ホストへの秘密鍵転送を拒否する
 */
export function createNoRedirectStagingFetch(
  allowedOrigin: string,
  baseFetch: typeof fetch = fetch
): typeof fetch {
  return (async (input: string | URL | Request, init?: RequestInit) => {
    const targetUrl =
      typeof input === 'string'
        ? input
        : input instanceof URL
          ? input.toString()
          : input.url;

    let parsed: URL;
    try {
      parsed = new URL(targetUrl);
    } catch {
      throw new Error('SDK_REQUEST_HOST_BLOCKED');
    }

    if (parsed.protocol !== 'https:' || parsed.origin !== allowedOrigin) {
      throw new Error('SDK_REQUEST_HOST_BLOCKED');
    }

    const res = await baseFetch(input, {
      ...init,
      redirect: 'manual',
    });

    if (res.status >= 300 && res.status < 400) {
      throw new Error(`SDK_REQUEST_REDIRECT_BLOCKED: status=${res.status}`);
    }

    return res;
  }) as typeof fetch;
}

export async function verifyStagingSupabase(
  env: Record<string, string | undefined> = process.env,
  deps: VerifyStagingDependencies = {}
): Promise<StagingVerificationSummary> {
  const fetchImpl = deps.fetchImpl ?? fetch;
  const createReadOnlyClient =
    deps.createReadOnlyClient ??
    ((url: string, key: string) =>
      createClient(url, key, {
        global: {
          fetch: createNoRedirectStagingFetch(url, fetchImpl),
        },
      }) as unknown as ReadOnlySupabaseClientLike);

  console.log('=== [1. 環境変数安全ガード検証 (本番接続禁止・ステージング限定)] ===');
  const { supabaseUrl, secretKey, publishableKey } = assertStagingVerificationEnv(env);

  console.log('✅ 環境変数の安全性・厳格性検証をクリアしました (本番Ref遮断・ステージングURL厳密一致・キー形式確認完了)');

  const isNewFormat = secretKey.startsWith('sb_secret_');
  console.log(`- 接続先オリジン: ${supabaseUrl}`);
  console.log(`- Supabase Secret Key 形式: ${isNewFormat ? '新形式 (sb_secret_*)' : 'その他'}`);
  console.log(`- Supabase Publishable Key 形式: sb_publishable_* 確認済み`);
  console.log(`- Stripe キー形式: sk_test_* / pk_test_* 確認済み (Stripe API 呼び出しなし)`);
  console.log(`- 秘密情報・認証情報・実顧客情報のログ出力: なし`);

  const client = createReadOnlyClient(supabaseUrl, secretKey);

  console.log('\n=== [2. PostgREST 基本接続および事前スナップショット取得 (完全読み取り専用)] ===');
  const { error: tableError } = await client.from('orders').select('id').limit(1);
  if (tableError) {
    throw new Error(`ORDERS_CONNECT_FAILED: ${formatSafeErrorCode(tableError)}`);
  }
  console.log('✅ orders テーブルへの読み取り接続に成功しました');

  const { count: preOrderCount, error: preCountErr } = await client
    .from('orders')
    .select('*', { count: 'exact', head: true });
  if (preCountErr) {
    throw new Error(`PRE_SNAPSHOT_ORDERS_COUNT_FAILED: ${formatSafeErrorCode(preCountErr)}`);
  }

  const { data: preStoreState, error: preStateErr } = await client
    .from('orders')
    .select('id, items, customer_avatar, status, customer_name')
    .eq('id', 'STORE_STATE_001')
    .single();
  if (preStateErr) {
    throw new Error(`PRE_SNAPSHOT_STORE_STATE_FAILED: ${formatSafeErrorCode(preStateErr)}`);
  }

  const { data: preSeqData, error: preSeqErr } = await client
    .from('order_number_sequences')
    .select('store_id, order_date, last_number')
    .eq('store_id', 'kenocha_main')
    .order('order_date', { ascending: true });
  if (preSeqErr) {
    throw new Error(`PRE_SNAPSHOT_SEQUENCE_FAILED: ${formatSafeErrorCode(preSeqErr)}`);
  }

  const preSnapshot: VerificationSnapshot = {
    orderCount: preOrderCount ?? null,
    storeState: preStoreState ?? null,
    seqData: preSeqData ?? null,
  };
  assertValidSnapshot(preSnapshot, 'pre');

  console.log(`- 比較対象1 (orders 全件数): ${preSnapshot.orderCount} 件`);
  console.log(`- 比較対象2 (STORE_STATE_001): 取得完了`);
  console.log(`- 比較対象3 (order_number_sequences / kenocha_main): ${(preSnapshot.seqData as unknown[]).length} 件`);

  console.log('\n=== [3. PostgREST OpenAPI スキーマ公開状況確認 (GET /rest/v1/ のみ・RPC POST 0件)] ===');
  console.log(
    'ℹ️ 本スクリプトは完全読み取り専用です。一時 Auth ユーザーの作成・削除および全8 RPC の実呼び出し (POST) は行いません。'
  );
  console.log(
    'ℹ️ 実際の PostgreSQL DB 実行権限 (ACL 42501) は読み取り専用 SQL 監査 (Phase A-3) およびローカル独立 PostgreSQL 検証で確認してください。'
  );

  const serviceExposedRpcPaths = await fetchExposedRpcPaths(
    supabaseUrl,
    secretKey,
    'service_role',
    fetchImpl
  );
  const anonExposedRpcPaths = await fetchExposedRpcPaths(
    supabaseUrl,
    publishableKey,
    'anon',
    fetchImpl
  );

  const rpcResults: RpcVerificationResult[] = [];
  const allCheckStatuses: CheckStatus[] = [];

  for (const rpc of RPC_NAMES) {
    const expectedPath = `/rpc/${rpc}`;
    const serviceRoleSchemaStatus: 'PASS' | 'FAIL' = serviceExposedRpcPaths.has(expectedPath)
      ? 'PASS'
      : 'FAIL';
    const anonSchemaStatus: 'PASS' | 'FAIL' = anonExposedRpcPaths.has(expectedPath)
      ? 'FAIL'
      : 'PASS';
    const authenticatedCheckStatus = 'SKIPPED' as const;

    allCheckStatuses.push(serviceRoleSchemaStatus, anonSchemaStatus, authenticatedCheckStatus);

    const overallStatus: CheckStatus =
      serviceRoleSchemaStatus === 'FAIL' || anonSchemaStatus === 'FAIL'
        ? 'FAIL'
        : 'SKIPPED';

    rpcResults.push({
      rpcName: rpc,
      serviceRoleMode: 'openapi_schema_readonly',
      serviceRoleSchemaStatus,
      anonSchemaStatus,
      authenticatedCheckStatus,
      dbExecuteAclVerified: false,
      overallStatus,
    });

    console.log(
      `- RPC: ${rpc} | service_role(OpenAPI公開): ${serviceRoleSchemaStatus} | anon(OpenAPI非公開): ${anonSchemaStatus} | authenticated(DB実行ACL): ${authenticatedCheckStatus}`
    );
  }

  console.log('\n=== [4. 事後スナップショット照合 (比較対象3項目限定)] ===');
  const { count: probeOrders, error: remOrderErr } = await client
    .from('orders')
    .select('*', { count: 'exact', head: true })
    .eq('store_id', PROBE_STORE_KEY);
  if (remOrderErr) {
    throw new Error(`POST_CHECK_PROBE_ORDERS_FAILED: ${formatSafeErrorCode(remOrderErr)}`);
  }
  if (typeof probeOrders !== 'number' || !Number.isInteger(probeOrders)) {
    throw new Error('SNAPSHOT_INCOMPLETE: probe orders count is indeterminate (null or invalid).');
  }
  if (probeOrders > 0) {
    throw new Error(`CRITICAL_SIDE_EFFECT_DETECTED: Probe order records exist (${probeOrders} records).`);
  }

  const { count: probeSeqs, error: remSeqErr } = await client
    .from('order_number_sequences')
    .select('*', { count: 'exact', head: true })
    .eq('store_id', PROBE_STORE_KEY);
  if (remSeqErr) {
    throw new Error(`POST_CHECK_PROBE_SEQUENCES_FAILED: ${formatSafeErrorCode(remSeqErr)}`);
  }
  if (typeof probeSeqs !== 'number' || !Number.isInteger(probeSeqs)) {
    throw new Error('SNAPSHOT_INCOMPLETE: probe sequence count is indeterminate (null or invalid).');
  }
  if (probeSeqs > 0) {
    throw new Error(`CRITICAL_SIDE_EFFECT_DETECTED: Probe sequence records exist (${probeSeqs} records).`);
  }

  const { count: postOrderCount, error: postCountErr } = await client
    .from('orders')
    .select('*', { count: 'exact', head: true });
  if (postCountErr) {
    throw new Error(`POST_SNAPSHOT_ORDERS_COUNT_FAILED: ${formatSafeErrorCode(postCountErr)}`);
  }

  const { data: postStoreState, error: postStateErr } = await client
    .from('orders')
    .select('id, items, customer_avatar, status, customer_name')
    .eq('id', 'STORE_STATE_001')
    .single();
  if (postStateErr) {
    throw new Error(`POST_SNAPSHOT_STORE_STATE_FAILED: ${formatSafeErrorCode(postStateErr)}`);
  }

  const { data: postSeqData, error: postSeqErr } = await client
    .from('order_number_sequences')
    .select('store_id, order_date, last_number')
    .eq('store_id', 'kenocha_main')
    .order('order_date', { ascending: true });
  if (postSeqErr) {
    throw new Error(`POST_SNAPSHOT_SEQUENCE_FAILED: ${formatSafeErrorCode(postSeqErr)}`);
  }

  const postSnapshot: VerificationSnapshot = {
    orderCount: postOrderCount ?? null,
    storeState: postStoreState ?? null,
    seqData: postSeqData ?? null,
  };
  assertPostVerificationSnapshotsMatch(preSnapshot, postSnapshot);

  const evaluation = evaluateOverallVerificationStatus(allCheckStatuses);
  if (evaluation.overallStatus === 'FAIL') {
    const failedRpcs = rpcResults
      .filter((r) => r.serviceRoleSchemaStatus === 'FAIL' || r.anonSchemaStatus === 'FAIL')
      .map((r) => r.rpcName);
    throw new Error(`OPENAPI_SCHEMA_VERIFICATION_FAILED: failedRpcs=${failedRpcs.join(',')}`);
  }

  const comparedTargets = [
    'orders_total_count',
    'orders.STORE_STATE_001',
    'order_number_sequences(store_id=kenocha_main)',
  ] as const;

  console.log('✅ 比較対象3項目（orders全件数 / STORE_STATE_001 / kenocha_main採番シーケンス）に検証前後の差分なし');
  console.log('ℹ️ 比較対象外テーブル・列の変更有無までは本スナップショットの保証範囲外です。');
  console.log(
    `📊 検証集計: overall=${evaluation.overallStatus} (PASS=${evaluation.passCount}, FAIL=${evaluation.failCount}, SKIPPED=${evaluation.skippedCount})`
  );
  console.log(
    'ℹ️ SKIPPED項目（authenticated DB実行ACL）を含むため、本結果単独で全権限検証完了とはみなしません。'
  );

  return {
    supabaseUrl,
    isNewFormat,
    overallStatus: evaluation.overallStatus,
    passCount: evaluation.passCount,
    failCount: evaluation.failCount,
    skippedCount: evaluation.skippedCount,
    dbExecuteAclVerified: false,
    comparedTargets,
    rpcResults,
  };
}

if (process.argv[1]?.endsWith('verify-supabase-staging.ts')) {
  verifyStagingSupabase()
    .then(() => {
      console.log('\n=== 読み取り専用検証終了 ===');
    })
    .catch((err: unknown) => {
      console.error(`\n❌ 検証失敗: ${resolveSafeErrorCode(err)}`);
      process.exit(1);
    });
}
