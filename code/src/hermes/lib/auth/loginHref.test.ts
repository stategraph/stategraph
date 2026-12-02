/**
 * Tests for the login redirect of an unauthenticated visitor
 * Run with: npx tsx lib/auth/loginHref.test.ts
 */

import assert from 'node:assert';
import { loginHref } from './loginHref';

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

test('a Start link landing keeps signup and ph_did in next', () => {
  const href = loginHref('/?signup=1&ph_did=01a20898-0a6a-7ca6');
  assert.equal(href, '/login?next=%2F%3Fsignup%3D1%26ph_did%3D01a20898-0a6a-7ca6');
  const next = new URLSearchParams(href.slice(href.indexOf('?') + 1)).get('next');
  assert.equal(next, '/?signup=1&ph_did=01a20898-0a6a-7ca6');
});

test('the path itself goes into next', () => {
  assert.equal(loginHref('/states'), '/login?next=%2Fstates');
});

test('the login page and an empty path get no next', () => {
  assert.equal(loginHref('/login'), '/login');
  assert.equal(loginHref(''), '/login');
});

if (failures > 0) {
  console.error(`\n${failures} test(s) failed`);
  process.exit(1);
}
