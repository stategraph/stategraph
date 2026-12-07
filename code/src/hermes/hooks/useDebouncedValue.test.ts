/**
 * Tests for useDebouncedValue.
 *
 * Only the first render is checked. The timer lives in an effect, and running effects needs a DOM,
 * which this package's tests do not have: react-dom/server renders once and runs none. The first
 * render is the part a page relies on when it loads: a search read from the URL must drive the
 * first query at once, not after the pause, or the list would load unfiltered first.
 *
 * Run with: npx tsx hooks/useDebouncedValue.test.ts
 */

import assert from "node:assert";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { useDebouncedValue } from "./useDebouncedValue";

function Probe({ value }: { value: string }) {
  return createElement("span", null, useDebouncedValue(value, 300));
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

test("the first render returns the value itself", () => {
  assert.equal(renderToStaticMarkup(createElement(Probe, { value: "ann" })), "<span>ann</span>");
});

if (failures > 0) process.exit(1);
