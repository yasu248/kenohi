import test from 'node:test';
import assert from 'node:assert/strict';
import {
  READ_ONLY_SCHEMA_ONLY_SERVICE_ROLE_RPCS,
  RPC_NAMES,
  assertNoMutatingServiceRoleProbe,
  assertPostVerificationSnapshotsMatch,
  assertStagingVerificationEnv,
  assertValidSnapshot,
  classifyRpcDenyOutcome,
  createNoRedirectStagingFetch,
  evaluateOverallVerificationStatus,
  fetchExposedRpcPaths,
  fetchServiceRoleExposedRpcPaths,
  formatSafeErrorCode,
  isStrictPostgresAclDenied,
  resolveSafeErrorCode,
  verifyStagingSupabase,
  type ReadOnlySupabaseClientLike,
} from '../scripts/verify-supabase-staging.ts';

const SYNTHETIC_SECRET_KEY = ['sb', 'secret', 'dummy_staging_key_for_unit_test'].join('_');
const SYNTHETIC_PUBLISHABLE_KEY = ['sb', 'publishable', 'dummy_staging_key'].join('_');
const SYNTHETIC_STRIPE_TEST_KEY = ['sk', 'test', 'dummy_staging_key'].join('_');
const SYNTHETIC_STRIPE_LIVE_KEY = ['sk', 'live', 'forbidden_key'].join('_');
const SYNTHETIC_STRIPE_PUB_KEY = ['pk', 'test', 'dummy_staging_key'].join('_');

const VALID_STAGING_ENV: Record<string, string> = {
  APP_ENV: 'staging',
  NODE_ENV: 'development',
  SUPABASE_URL: 'https://zqcniawwhtnfcxkkwauu.supabase.co',
  SUPABASE_SECRET_KEY: SYNTHETIC_SECRET_KEY,
  NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY: SYNTHETIC_PUBLISHABLE_KEY,
  STRIPE_SECRET_KEY: SYNTHETIC_STRIPE_TEST_KEY,
  NEXT_PUBLIC_STRIPE_PUBLISHABLE_KEY: SYNTHETIC_STRIPE_PUB_KEY,
  STAFF_PASSWORD: 'StrongRandomStaffPass!2026#Unique',
  ADMIN_PASSWORD: 'StrongRandomAdminPass!2026#Unique',
  AUTH_SESSION_SECRET: '0123456789abcdef0123456789abcdef0123456789abcdef',
};

test('[verify-supabase-staging] 本番Supabase接続の厳格な拒否とステージング限定ガード', async (t) => {
  await t.test('1. 本番 Project Ref (liyjwvgtavfjiohwryox) を含む URL を即時拒否する', () => {
    assert.throws(
      () =>
        assertStagingVerificationEnv({
          ...VALID_STAGING_ENV,
          SUPABASE_URL: 'https://liyjwvgtavfjiohwryox.supabase.co',
        }),
      /PRODUCTION|liyjwvgtavfjiohwryox|Production/i
    );
  });

  await t.test('2. APP_ENV=production を即時拒否する', () => {
    assert.throws(
      () =>
        assertStagingVerificationEnv({
          ...VALID_STAGING_ENV,
          APP_ENV: 'production',
        }),
      /APP_ENV=staging/
    );
  });

  await t.test('3. Stripe Live キー (sk_live_*) の混入を即時拒否する', () => {
    assert.throws(
      () =>
        assertStagingVerificationEnv({
          ...VALID_STAGING_ENV,
          STRIPE_SECRET_KEY: SYNTHETIC_STRIPE_LIVE_KEY,
        }),
      /sk_live_|sk_test_/
    );
  });

  await t.test('4. 正常なステージング環境設定のみ通過する', () => {
    const res = assertStagingVerificationEnv(VALID_STAGING_ENV);
    assert.equal(res.supabaseUrl, 'https://zqcniawwhtnfcxkkwauu.supabase.co');
  });
});

test('[verify-supabase-staging] 完全読み取り専用ガード・全8RPC実呼び出し禁止・OpenAPI GET検証', async (t) => {
  await t.test('1. 全8個のRPCすべてが OpenAPI 読み取り専用対象に含まれる', () => {
    assert.equal(READ_ONLY_SCHEMA_ONLY_SERVICE_ROLE_RPCS.size, RPC_NAMES.length);
    for (const rpc of RPC_NAMES) {
      assert.equal(READ_ONLY_SCHEMA_ONLY_SERVICE_ROLE_RPCS.has(rpc), true);
    }
  });

  await t.test('2. 全8個のRPCについて service_role / anon / authenticated いずれの実呼び出しプローブも禁止する', () => {
    for (const rpc of RPC_NAMES) {
      assert.throws(() => assertNoMutatingServiceRoleProbe(rpc, 'service_role'), /MUTATING_PROBE_FORBIDDEN/);
      assert.throws(() => assertNoMutatingServiceRoleProbe(rpc, 'anon'), /MUTATING_PROBE_FORBIDDEN/);
      assert.throws(() => assertNoMutatingServiceRoleProbe(rpc, 'authenticated'), /MUTATING_PROBE_FORBIDDEN/);
    }
  });

  await t.test('3. OpenAPI GET (/rest/v1/) による読み取り専用スキーマ取得が redirect: manual で正常に動作する', async () => {
    let capturedMethod = '';
    let capturedRedirect: RequestRedirect | undefined;
    const mockFetch = (async (_url: string | URL | Request, init?: RequestInit) => {
      capturedMethod = init?.method || '';
      capturedRedirect = init?.redirect;
      return new Response(
        JSON.stringify({
          swagger: '2.0',
          paths: {
            '/rpc/update_store_state_tx': {},
            '/rpc/next_order_number': {},
          },
        }),
        { status: 200, headers: { 'content-type': 'application/openapi+json' } }
      );
    }) as typeof fetch;

    const paths = await fetchServiceRoleExposedRpcPaths(
      'https://zqcniawwhtnfcxkkwauu.supabase.co',
      SYNTHETIC_SECRET_KEY,
      mockFetch
    );
    assert.equal(capturedMethod, 'GET');
    assert.equal(capturedRedirect, 'manual');
    assert.equal(paths.has('/rpc/update_store_state_tx'), true);
    assert.equal(paths.has('/rpc/next_order_number'), true);
  });

  await t.test('4. OpenAPI異常レスポンス拒否: HTTP失敗・3xxリダイレクト・JSON解析失敗・非OpenAPI文書・不正pathsを拒否し、正常な空pathsのみ許可する', async () => {
    const makeMockFetch = (body: string, status = 200) =>
      (async () => new Response(body, { status })) as typeof fetch;

    // 正常な空の paths は許可（0件 Set を返す）
    const emptyPaths = await fetchExposedRpcPaths(
      'https://zqcniawwhtnfcxkkwauu.supabase.co',
      SYNTHETIC_PUBLISHABLE_KEY,
      'anon',
      makeMockFetch(JSON.stringify({ swagger: '2.0', paths: {} }), 200)
    );
    assert.equal(emptyPaths.size, 0);

    // 3xx リダイレクト拒否
    await assert.rejects(
      () =>
        fetchExposedRpcPaths(
          'https://zqcniawwhtnfcxkkwauu.supabase.co',
          SYNTHETIC_SECRET_KEY,
          'service_role',
          makeMockFetch('', 302)
        ),
      /OPENAPI_SCHEMA_REDIRECT_BLOCKED/
    );

    // HTTP エラー拒否 (anon であっても PASS 扱いしない)
    await assert.rejects(
      () =>
        fetchExposedRpcPaths(
          'https://zqcniawwhtnfcxkkwauu.supabase.co',
          SYNTHETIC_PUBLISHABLE_KEY,
          'anon',
          makeMockFetch('Unauthorized', 401)
        ),
      /OPENAPI_SCHEMA_FETCH_FAILED/
    );

    // JSON 解析失敗
    await assert.rejects(
      () =>
        fetchExposedRpcPaths(
          'https://zqcniawwhtnfcxkkwauu.supabase.co',
          SYNTHETIC_PUBLISHABLE_KEY,
          'anon',
          makeMockFetch('not-valid-json', 200)
        ),
      /OPENAPI_SCHEMA_INVALID_JSON/
    );

    // OpenAPI/Swagger バージョン欠落文書
    await assert.rejects(
      () =>
        fetchExposedRpcPaths(
          'https://zqcniawwhtnfcxkkwauu.supabase.co',
          SYNTHETIC_PUBLISHABLE_KEY,
          'anon',
          makeMockFetch(JSON.stringify({ paths: {} }), 200)
        ),
      /OPENAPI_SCHEMA_INVALID_DOCUMENT/
    );

    // 不正な paths (欠落 / null / 配列 / 文字列)
    const invalidBodies = [
      JSON.stringify({ swagger: '2.0' }),
      JSON.stringify({ swagger: '2.0', paths: null }),
      JSON.stringify({ swagger: '2.0', paths: [] }),
      JSON.stringify({ swagger: '2.0', paths: 'invalid' }),
    ];
    for (const body of invalidBodies) {
      await assert.rejects(
        () =>
          fetchExposedRpcPaths(
            'https://zqcniawwhtnfcxkkwauu.supabase.co',
            SYNTHETIC_PUBLISHABLE_KEY,
            'anon',
            makeMockFetch(body, 200)
          ),
        /OPENAPI_SCHEMA_INVALID_PATHS/
      );
    }
  });

  await t.test('5. デフォルト実行経路モックテスト: RPC POST・Auth作成削除・DB更新・Stripe呼び出しが一切発生せず PARTIAL_PASS_WITH_SKIPPED を返す', async () => {
    const fetchCalls: Array<{ url: string; method: string; redirect?: RequestRedirect }> = [];
    let rpcCalled = false;
    let authCalled = false;
    let writeCalled = false;

    const mockFetch = (async (url: string | URL | Request, init?: RequestInit) => {
      const urlStr = String(url);
      const method = init?.method || 'GET';
      fetchCalls.push({ url: urlStr, method, redirect: init?.redirect });
      if (method !== 'GET') {
        writeCalled = true;
      }
      const headers = (init?.headers ?? {}) as Record<string, string>;
      const isServiceRole = headers.apikey === SYNTHETIC_SECRET_KEY;
      const paths: Record<string, unknown> = {};
      if (isServiceRole) {
        for (const rpc of RPC_NAMES) {
          paths[`/rpc/${rpc}`] = {};
        }
      }
      return new Response(JSON.stringify({ swagger: '2.0', paths }), {
        status: 200,
        headers: { 'content-type': 'application/openapi+json' },
      });
    }) as typeof fetch;

    const mockClient: ReadOnlySupabaseClientLike & {
      rpc: () => never;
      auth: { admin: { createUser: () => never; deleteUser: () => never } };
    } = {
      rpc: () => {
        rpcCalled = true;
        throw new Error('RPC must never be called');
      },
      auth: {
        admin: {
          createUser: () => {
            authCalled = true;
            throw new Error('Auth createUser must never be called');
          },
          deleteUser: () => {
            authCalled = true;
            throw new Error('Auth deleteUser must never be called');
          },
        },
      },
      from: (table: string) => ({
        select: (_columns: string, options?: { count?: 'exact'; head?: boolean }) => {
          const basePromise = Promise.resolve(
            options?.head
              ? { count: table === 'orders' ? 1 : 0, error: null }
              : { data: [], error: null }
          );
          return Object.assign(basePromise, {
            limit: () => Promise.resolve({ data: [{ id: 'STORE_STATE_001' }], error: null }),
            eq: (_col: string, val: string) => {
              const eqPromise = Promise.resolve(
                options?.head
                  ? { count: val === '__probe_acl_test__' ? 0 : 1, error: null }
                  : { data: [], error: null }
              );
              return Object.assign(eqPromise, {
                single: () =>
                  Promise.resolve({
                    data: {
                      id: 'STORE_STATE_001',
                      items: [],
                      customer_avatar: '{"isManualOpen":false,"date":"2026-11-21","soldOutItems":[]}',
                      status: 'active',
                      customer_name: 'STORE_STATE',
                    },
                    error: null,
                  }),
                order: () =>
                  Promise.resolve({
                    data: [{ store_id: 'kenocha_main', order_date: '2026-11-20', last_number: 4314 }],
                    error: null,
                  }),
              });
            },
          });
        },
      }),
    };

    const summary = await verifyStagingSupabase(VALID_STAGING_ENV, {
      fetchImpl: mockFetch,
      createReadOnlyClient: () => mockClient,
    });

    assert.equal(rpcCalled, false);
    assert.equal(authCalled, false);
    assert.equal(writeCalled, false);
    assert.equal(fetchCalls.length, 2);
    assert.equal(
      fetchCalls.every((c) => c.method === 'GET' && c.redirect === 'manual' && c.url.endsWith('/rest/v1/')),
      true
    );
    assert.equal(summary.overallStatus, 'PARTIAL_PASS_WITH_SKIPPED');
    assert.equal(summary.dbExecuteAclVerified, false);
    assert.equal(summary.passCount, 16);
    assert.equal(summary.failCount, 0);
    assert.equal(summary.skippedCount, 8);
    assert.equal(
      summary.rpcResults.every((r) => r.authenticatedCheckStatus === 'SKIPPED'),
      true
    );
  });
});

test('[verify-supabase-staging] PASS / FAIL / SKIPPED 判定および認証エラーとACL拒否の厳密区別', async (t) => {
  await t.test('1. PGRST301 (認証エラー) を PostgreSQL ACL 拒否 (42501) と同一視しない', () => {
    assert.equal(classifyRpcDenyOutcome('42501', 'permission denied for function'), 'ACL_DENIED_42501');
    assert.equal(isStrictPostgresAclDenied('42501', 'permission denied for function'), true);

    assert.equal(classifyRpcDenyOutcome('PGRST301', 'JWT expired'), 'AUTH_ERROR_PGRST301');
    assert.equal(isStrictPostgresAclDenied('PGRST301', 'JWT expired'), false);

    assert.equal(classifyRpcDenyOutcome('PGRST202', 'Could not find function'), 'SCHEMA_NOT_EXPOSED_PGRST202');
    assert.equal(isStrictPostgresAclDenied('PGRST202', 'Could not find function'), false);
  });

  await t.test('2. PASS / FAIL / SKIPPED 集計: SKIPPED がある場合は PASS 扱いせず PARTIAL_PASS_WITH_SKIPPED とし、FAIL がある場合は FAIL とする', () => {
    const allPass = evaluateOverallVerificationStatus(['PASS', 'PASS']);
    assert.equal(allPass.overallStatus, 'PASS');
    assert.equal(allPass.skippedCount, 0);

    const withSkipped = evaluateOverallVerificationStatus(['PASS', 'SKIPPED']);
    assert.equal(withSkipped.overallStatus, 'PARTIAL_PASS_WITH_SKIPPED');
    assert.equal(withSkipped.passCount, 1);
    assert.equal(withSkipped.skippedCount, 1);

    const withFail = evaluateOverallVerificationStatus(['PASS', 'SKIPPED', 'FAIL']);
    assert.equal(withFail.overallStatus, 'FAIL');
    assert.equal(withFail.failCount, 1);
  });
});

test('[verify-supabase-staging] スナップショット取得失敗・不確定状態・不一致の厳格判定', async (t) => {
  const baseSnapshot = {
    orderCount: 1,
    storeState: {
      id: 'STORE_STATE_001',
      items: [],
      customer_avatar: '{"isManualOpen":false,"date":"2026-11-21","soldOutItems":[],"openHistory":[]}',
      status: 'active',
      customer_name: 'STORE_STATE',
    },
    seqData: [{ store_id: 'kenocha_main', order_date: '2026-11-20', last_number: 4314 }],
  };

  await t.test('1. 全項目完全一致時は正常通過する', () => {
    assert.doesNotThrow(() =>
      assertPostVerificationSnapshotsMatch(baseSnapshot, structuredClone(baseSnapshot))
    );
  });

  await t.test('2. count=null 等の取得不確定状態を 0 件扱いせず SNAPSHOT_INCOMPLETE で失敗させる', () => {
    assert.throws(
      () => assertValidSnapshot({ ...baseSnapshot, orderCount: null }, 'pre'),
      /SNAPSHOT_INCOMPLETE/
    );
    assert.throws(
      () => assertPostVerificationSnapshotsMatch(baseSnapshot, { ...baseSnapshot, orderCount: null }),
      /SNAPSHOT_INCOMPLETE/
    );
    assert.throws(
      () => assertValidSnapshot({ ...baseSnapshot, storeState: null }, 'post'),
      /SNAPSHOT_INCOMPLETE/
    );
    assert.throws(
      () => assertValidSnapshot({ ...baseSnapshot, seqData: null }, 'post'),
      /SNAPSHOT_INCOMPLETE/
    );
  });

  await t.test('3. STORE_STATE_001 が1文字でも変化した場合 (storeStateMatch=false) は必ず例外で失敗する', () => {
    const mutated = structuredClone(baseSnapshot);
    mutated.storeState.customer_avatar = '{"isManualOpen":true,"date":"1970-01-01","soldOutItems":[],"openHistory":[]}';
    assert.throws(
      () => assertPostVerificationSnapshotsMatch(baseSnapshot, mutated),
      /CRITICAL_SIDE_EFFECT_DETECTED.*storeStateMatch=false/
    );
  });

  await t.test('4. 注文件数または採番シーケンスが変化した場合も必ず例外で失敗する', () => {
    const mutatedCount = structuredClone(baseSnapshot);
    mutatedCount.orderCount = 2;
    assert.throws(
      () => assertPostVerificationSnapshotsMatch(baseSnapshot, mutatedCount),
      /CRITICAL_SIDE_EFFECT_DETECTED.*orderCountMatch=false/
    );

    const mutatedSeq = structuredClone(baseSnapshot);
    mutatedSeq.seqData[0].last_number = 4315;
    assert.throws(
      () => assertPostVerificationSnapshotsMatch(baseSnapshot, mutatedSeq),
      /CRITICAL_SIDE_EFFECT_DETECTED.*seqMatch=false/
    );
  });

  await t.test('5. 固定エラーコード化と秘密情報非露出: 未知例外・秘密情報含有例外・未検証外部error.codeがログへ露出しない', () => {
    assert.equal(resolveSafeErrorCode(new Error('OPENAPI_SCHEMA_INVALID_PATHS: role=anon')), 'OPENAPI_SCHEMA_INVALID_PATHS');
    assert.equal(resolveSafeErrorCode(new Error('SNAPSHOT_INCOMPLETE: count is null')), 'SNAPSHOT_INCOMPLETE');

    const secretErr = new Error(`${SYNTHETIC_SECRET_KEY} leaked at https://zqcniawwhtnfcxkkwauu.supabase.co: detail`);
    const resolved = resolveSafeErrorCode(secretErr);
    assert.equal(resolved, 'UNKNOWN_ERROR');
    assert.equal(resolved.includes(SYNTHETIC_SECRET_KEY), false);

    assert.equal(formatSafeErrorCode({ code: '42501' }), 'code=42501');
    assert.equal(formatSafeErrorCode({ code: 'PGRST301' }), 'code=PGRST301');

    const unsafeExtCode = formatSafeErrorCode({ code: `CUSTOM_${SYNTHETIC_SECRET_KEY}` });
    assert.equal(unsafeExtCode, 'code=EXTERNAL_ERROR');
    assert.equal(unsafeExtCode.includes(SYNTHETIC_SECRET_KEY), false);
  });

  await t.test('6. SDK専用fetchのリダイレクト拒否および外部ホスト遮断: SELECT/HEADで redirect: manual を強制し3xx・別ホストを拒否する', async () => {
    const allowedOrigin = 'https://zqcniawwhtnfcxkkwauu.supabase.co';
    let capturedRedirect: RequestRedirect | undefined;
    let baseFetchCalled = false;

    const okFetch = createNoRedirectStagingFetch(allowedOrigin, (async (_input, init) => {
      baseFetchCalled = true;
      capturedRedirect = init?.redirect;
      return new Response('[]', { status: 200 });
    }) as typeof fetch);

    const res = await okFetch(`${allowedOrigin}/rest/v1/orders?select=id&limit=1`, { method: 'GET' });
    assert.equal(baseFetchCalled, true);
    assert.equal(capturedRedirect, 'manual');
    assert.equal(res.status, 200);

    // 3xx リダイレクトを拒否
    const redirectFetch = createNoRedirectStagingFetch(allowedOrigin, (async () => {
      return new Response('', {
        status: 302,
        headers: { location: 'https://evil.example.com/steal' },
      });
    }) as typeof fetch);

    await assert.rejects(
      () => redirectFetch(`${allowedOrigin}/rest/v1/orders?select=*`, { method: 'HEAD' }),
      /SDK_REQUEST_REDIRECT_BLOCKED/
    );
    assert.equal(resolveSafeErrorCode(new Error('SDK_REQUEST_REDIRECT_BLOCKED: status=302')), 'SDK_REQUEST_REDIRECT_BLOCKED');

    // 外部ホストへの送信を baseFetch 実行前に遮断
    let evilFetchCalled = false;
    const hostGuardFetch = createNoRedirectStagingFetch(allowedOrigin, (async () => {
      evilFetchCalled = true;
      return new Response('', { status: 200 });
    }) as typeof fetch);

    await assert.rejects(
      () => hostGuardFetch('https://evil.example.com/rest/v1/orders', { method: 'GET' }),
      /SDK_REQUEST_HOST_BLOCKED/
    );
    assert.equal(evilFetchCalled, false);
    assert.equal(resolveSafeErrorCode(new Error('SDK_REQUEST_HOST_BLOCKED')), 'SDK_REQUEST_HOST_BLOCKED');
  });
});
