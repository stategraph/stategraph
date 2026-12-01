/**
 * Tests for carrying the website visitor id through the login page
 * Run with: npx tsx lib/auth/websiteVisitor.test.ts
 */

import assert from 'node:assert';
import {
  stashWebsiteVisitor,
  takeWebsiteVisitor,
  websiteVisitorId,
  withWebsiteVisitor,
} from './websiteVisitor';

let failures = 0;
function test(name: string, fn: () => void) {
  try {
    fn();
    console.log(`ok - ${name}`);
  } catch (e) {
    failures++;
    console.error(`FAIL - ${name}\n  ${e instanceof Error ? e.message : e}`);
  }
}

const params = (query: string) => new URLSearchParams(query);

test('ph_did on the login page goes into the return path', () => {
  assert.equal(withWebsiteVisitor('/', params('ph_did=0199abcd-1234')), '/?ph_did=0199abcd-1234');
});

test('the return path keeps its own query and hash', () => {
  assert.equal(
    withWebsiteVisitor('/invite?token=t#top', params('ph_did=0199abcd-1234')),
    '/invite?token=t&ph_did=0199abcd-1234#top'
  );
});

test('an id already in the return path wins', () => {
  const next = '/?signup=1&ph_did=from-start-link';
  assert.equal(withWebsiteVisitor(next, params('ph_did=from-login-link')), next);
});

test('no ph_did leaves the return path unchanged', () => {
  assert.equal(withWebsiteVisitor('/states?x=1', params('prompt=1')), '/states?x=1');
});

function memoryStore() {
  const items = new Map<string, string>();
  return {
    items,
    getItem: (k: string) => items.get(k) ?? null,
    setItem: (k: string, v: string) => void items.set(k, v),
    removeItem: (k: string) => void items.delete(k),
  };
}

const DAY = 24 * 60 * 60 * 1000;

test('a PostHog id is accepted, other values are not', () => {
  assert.equal(websiteVisitorId('01a20898-0a6a-7ca6-80fd-c8a5122239d7'), '01a20898-0a6a-7ca6-80fd-c8a5122239d7');
  assert.equal(websiteVisitorId(null), null);
  assert.equal(websiteVisitorId('short'), null);
  assert.equal(websiteVisitorId('01a2<script>0898'), null);
});

test('a kept id comes back once on a later sign-in', () => {
  const store = memoryStore();
  stashWebsiteVisitor(params('ph_did=01a20898-0a6a-7ca6'), 1000, store);
  assert.equal(takeWebsiteVisitor(1000 + DAY, store), '01a20898-0a6a-7ca6');
  assert.equal(takeWebsiteVisitor(1000 + DAY, store), null);
});

test('the newest id replaces the one kept before', () => {
  const store = memoryStore();
  stashWebsiteVisitor(params('ph_did=first-visit-id'), 1000, store);
  stashWebsiteVisitor(params('ph_did=second-visit-id'), 2000, store);
  assert.equal(takeWebsiteVisitor(3000, store), 'second-visit-id');
});

test('a query without a valid ph_did keeps nothing', () => {
  const store = memoryStore();
  stashWebsiteVisitor(params('next=%2F'), 1000, store);
  stashWebsiteVisitor(params('ph_did=bad'), 1000, store);
  assert.equal(store.items.size, 0);
});

test('an id older than seven days is dropped', () => {
  const store = memoryStore();
  stashWebsiteVisitor(params('ph_did=01a20898-0a6a-7ca6'), 1000, store);
  assert.equal(takeWebsiteVisitor(1000 + 8 * DAY, store), null);
  assert.equal(store.items.size, 0);
});

test('a malformed kept value is dropped', () => {
  const store = memoryStore();
  store.setItem('stategraph-website-visitor', 'not json');
  assert.equal(takeWebsiteVisitor(1000, store), null);
  assert.equal(store.items.size, 0);
});

if (failures > 0) {
  console.error(`\n${failures} test(s) failed`);
  process.exit(1);
}
