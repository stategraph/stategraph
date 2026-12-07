/**
 * Tests for CursorPager, the pager under the Admin users list and the members panel.
 *
 * The pager holds no state, so its markup is all there is to check: it is rendered once with
 * react-dom/server.
 *
 * Run with: npx tsx components/ui/cursor-pager.test.ts
 */

import assert from "node:assert";
import { createElement, type ComponentProps } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { CursorPager } from "./cursor-pager";

const noop = () => {};

function render(props: Partial<ComponentProps<typeof CursorPager>>): string {
  return renderToStaticMarkup(
    createElement(CursorPager, {
      shown: 3,
      noun: "members",
      atFirstPage: true,
      hasMore: false,
      onFirstPage: noop,
      onNext: noop,
      ...props,
    })
  );
}

/** Whether the button labelled `label` is disabled in `html`. */
function isDisabled(html: string, label: string): boolean {
  const button = html.match(new RegExp(`<button[^>]*>${label}</button>`));
  assert.ok(button, `no "${label}" button in ${html}`);
  return /\sdisabled=""/.test(button[0]);
}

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

test("nothing while the first page is the only one", () => {
  assert.equal(render({ atFirstPage: true, hasMore: false, total: 3 }), "");
});

test("without a total, the count says when more is available", () => {
  const html = render({ noun: "users", atFirstPage: true, hasMore: true });
  assert.ok(html.includes("Showing 3 users (more available)"), html);
  assert.equal(isDisabled(html, "First Page"), true);
  assert.equal(isDisabled(html, "Next"), false);
});

test("with a total, the count reads N of M", () => {
  const html = render({ total: 7, atFirstPage: false, hasMore: true });
  assert.ok(html.includes("Showing 3 of 7 members"), html);
  assert.ok(!html.includes("more available"), html);
});

test("on the last page, First Page is offered and Next is not", () => {
  const html = render({ total: 7, atFirstPage: false, hasMore: false });
  assert.equal(isDisabled(html, "First Page"), false);
  assert.equal(isDisabled(html, "Next"), true);
});

if (failures > 0) process.exit(1);
