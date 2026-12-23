import assert from "node:assert";
import type { StateFreeze } from "@/lib/api/client";
import {
  coversWorkspace,
  freezeScopeLabel,
  frozenStatus,
  isStaleFreezeError,
  reduceFreezes,
  removedFreezesFor,
  standingFreezesFor,
  stateFreezeErrorMessage,
  stateFreezesLoadErrorMessage,
  UNLOADED_FREEZES,
  type FreezesView,
} from "./freezes";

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

function freeze(id: string, fields: Partial<StateFreeze> = {}): StateFreeze {
  return {
    id,
    group_id: "g",
    created_by: "u",
    created_at: "2026-12-19T08:00:00Z",
    ...fields,
  };
}

const group = freeze("group");
const prod = freeze("prod", { workspace: "prod" });
const staging = freeze("staging", { workspace: "staging" });
const removedEarly = freeze("removed-early", {
  unfrozen_at: "2026-12-19T09:00:00Z",
  unfrozen_by: "u",
});
const removedLate = freeze("removed-late", {
  workspace: "prod",
  unfrozen_at: "2026-12-19T10:00:00Z",
  unfrozen_by: "u",
});

test("a freeze on the group covers every workspace", () => {
  assert.ok(coversWorkspace(group, "prod"));
  assert.ok(coversWorkspace(group, "default"));
});

test("a freeze on a workspace covers that workspace only", () => {
  assert.ok(coversWorkspace(prod, "prod"));
  assert.ok(!coversWorkspace(prod, "default"));
});

test("standing freezes: covering ones only, the group freeze first, removed ones left out", () => {
  const ids = standingFreezesFor([prod, staging, removedLate, group], "prod").map((l) => l.id);
  assert.deepStrictEqual(ids, ["group", "prod"]);
});

test("removed freezes: covering ones only, the most recently removed first", () => {
  const ids = removedFreezesFor([removedEarly, group, removedLate], "prod").map((l) => l.id);
  assert.deepStrictEqual(ids, ["removed-late", "removed-early"]);
  assert.deepStrictEqual(
    removedFreezesFor([removedLate], "default").map((l) => l.id),
    []
  );
});

test("scope label names the workspace, or all of them", () => {
  assert.strictEqual(freezeScopeLabel(group), "All workspaces");
  assert.strictEqual(freezeScopeLabel(prod), "Workspace prod");
});

function apiError(status: number, message: string, body: unknown = null): unknown {
  return Object.assign(new Error(message), { status, body });
}

const message = (err: unknown) => stateFreezeErrorMessage(err, "Failed to change the freeze.");

test("error messages by status", () => {
  assert.ok(message(apiError(403, "API error: 403 Forbidden")).includes("freeze capability"));
  assert.ok(message(apiError(409, "API error: 409 - STATE_FROZEN_ALREADY")).includes("already frozen"));
  assert.strictEqual(
    message(apiError(409, "API error: 409", { id: "STATE_APPLYING", data: "An apply is running." })),
    "An apply is running."
  );
  assert.ok(message(apiError(404, "API error: 404 - STATE_FREEZE_NOT_FOUND")).includes("No such freeze"));
  assert.ok(message(new TypeError("Failed to fetch")).includes("did not complete"));
  assert.strictEqual(message(apiError(500, "API error: 500")), "API error: 500");
  assert.strictEqual(message("thrown string"), "Failed to change the freeze.");
});

test("load error messages name the group, not a freeze", () => {
  assert.ok(stateFreezesLoadErrorMessage(apiError(404, "API error: 404")).includes("group"));
  assert.ok(!stateFreezesLoadErrorMessage(apiError(404, "API error: 404")).includes("freeze"));
  assert.ok(stateFreezesLoadErrorMessage(new TypeError("Failed to fetch")).includes("did not load"));
  assert.strictEqual(stateFreezesLoadErrorMessage(apiError(500, "API error: 500")), "API error: 500");
  assert.strictEqual(stateFreezesLoadErrorMessage("thrown string"), "Failed to load freezes.");
});

test("a 404 or a 409 on a freeze or an unfreeze calls for a reload", () => {
  assert.ok(isStaleFreezeError(apiError(404, "API error: 404")));
  assert.ok(isStaleFreezeError(apiError(409, "API error: 409")));
  assert.ok(!isStaleFreezeError(apiError(403, "API error: 403")));
  assert.ok(!isStaleFreezeError(new TypeError("Failed to fetch")));
});

const reduce = (view: FreezesView, ...events: Parameters<typeof reduceFreezes>[1][]) =>
  events.reduce(reduceFreezes, view);

test("a failed first load leaves the status unknown", () => {
  const view = reduce(UNLOADED_FREEZES, { type: "loadFailed", message: "down" });
  assert.strictEqual(frozenStatus(view, "prod"), null);
  assert.strictEqual(view.loadError, "down");
});

test("a load sets the status and clears the load error", () => {
  const view = reduce(
    UNLOADED_FREEZES,
    { type: "loadFailed", message: "down" },
    { type: "loaded", freezes: [staging] }
  );
  assert.strictEqual(frozenStatus(view, "prod"), false);
  assert.strictEqual(view.loadError, null);
});

test("a freeze is shown even when the reload after it fails", () => {
  const view = reduce(
    UNLOADED_FREEZES,
    { type: "loaded", freezes: [] },
    { type: "changed", freeze: prod },
    { type: "loadFailed", message: "down" }
  );
  assert.strictEqual(frozenStatus(view, "prod"), true);
  assert.deepStrictEqual(view.freezes?.map((f) => f.id), ["prod"]);
  assert.strictEqual(view.loadError, "down");
});

test("an unfreeze replaces the freeze even when the reload after it fails", () => {
  const unfrozen = { ...prod, unfrozen_at: "2026-12-19T11:00:00Z", unfrozen_by: "u" };
  const view = reduce(
    UNLOADED_FREEZES,
    { type: "loaded", freezes: [prod] },
    { type: "changed", freeze: unfrozen },
    { type: "loadFailed", message: "down" }
  );
  assert.strictEqual(frozenStatus(view, "prod"), false);
  assert.deepStrictEqual(view.freezes, [unfrozen]);
});

test("a reset forgets the freezes of the previous state", () => {
  const view = reduce(UNLOADED_FREEZES, { type: "loaded", freezes: [prod] }, { type: "reset" });
  assert.strictEqual(frozenStatus(view, "prod"), null);
});

if (failures > 0) {
  console.error(`${failures} test(s) failed`);
  process.exit(1);
}
