/**
 * Tests for listTenantMembers, the client half of GET /api/v1/tenants/{tenant_id}/members.
 *
 * The server once ignored `search`, so typing in the members search box changed nothing (#2065).
 * These tests pin the client half of the parameter's way: what MembersPanel passes reaches the query
 * string, every character of it intact, and an empty search is left out rather than sent as
 * `search=`.
 *
 * fetch is stubbed at the global level, as in addTenantMember.test.ts.
 *
 * Run with: npx tsx lib/api/listTenantMembers.test.ts
 */

import assert from "node:assert";
import { listTenantMembers } from "./client";

const emptyPage = { members: [], total_count: 0, limit: 25, has_more: false };

/** The URL of the single request `call` makes, fetch answering it with an empty page. */
async function requestedUrl(call: () => Promise<unknown>): Promise<URL> {
  const urls: string[] = [];
  const prev = globalThis.fetch;
  globalThis.fetch = (async (input: RequestInfo | URL) => {
    urls.push(String(input));
    return new Response(JSON.stringify(emptyPage), {
      status: 200,
      headers: { "content-type": "application/json" },
    });
  }) as typeof globalThis.fetch;
  try {
    await call();
  } finally {
    globalThis.fetch = prev;
  }
  assert.equal(urls.length, 1);
  return new URL(urls[0], "http://console.test");
}

const tests: [string, () => Promise<void>][] = [
  [
    "search, cursor and limit reach the query string",
    async () => {
      const url = await requestedUrl(() =>
        listTenantMembers("tenant-1", { search: "Ann", cursor: "c1", limit: 50 })
      );
      assert.ok(url.pathname.endsWith("/api/v1/tenants/tenant-1/members"), url.pathname);
      assert.equal(url.searchParams.get("search"), "Ann");
      assert.equal(url.searchParams.get("cursor"), "c1");
      assert.equal(url.searchParams.get("limit"), "50");
    },
  ],
  [
    "a search holding reserved characters arrives verbatim",
    async () => {
      const url = await requestedUrl(() =>
        listTenantMembers("tenant-1", { search: "a_b%c&d=e f+g" })
      );
      assert.equal(url.searchParams.get("search"), "a_b%c&d=e f+g");
    },
  ],
  [
    "an empty search is left out",
    async () => {
      const url = await requestedUrl(() => listTenantMembers("tenant-1", { search: "" }));
      assert.equal(url.searchParams.has("search"), false);
    },
  ],
];

(async () => {
  let failures = 0;
  for (const [name, fn] of tests) {
    try {
      await fn();
      console.log(`ok - ${name}`);
    } catch (e) {
      failures++;
      console.error(`FAIL - ${name}\n  ${e instanceof Error ? e.message : e}`);
    }
  }
  process.exit(failures > 0 ? 1 : 0);
})();
