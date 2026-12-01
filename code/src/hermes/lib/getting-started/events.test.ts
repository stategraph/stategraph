/**
 * Run with: npx tsx lib/getting-started/events.test.ts
 */

import assert from "node:assert/strict";
import type { AccessTokenSummary } from "@/lib/api/client";
import {
  MIGRATE_PATH,
  MIGRATE_STEP_NAMES,
  isFirstApiKey,
  migrateAdvanceEvents,
} from "./events";
import { getSteps, type WizardStep } from "./wizard-state";

function token(id: string, ownerId: string): AccessTokenSummary {
  return {
    id,
    name: "key",
    created_at: "2026-11-30T00:00:00Z",
    owner_id: ownerId,
    owner_name: "owner",
    owner_type: "user",
  };
}

const tests: Array<{ name: string; run: () => void }> = [
  {
    name: "each forward step sends step_completed with the migrate path and its position",
    run: () => {
      assert.deepEqual(
        migrateAdvanceEvents({ orchestration: false, currentStep: "velocity-api-key" }),
        [
          {
            name: "getting_started_step_completed",
            props: { path: MIGRATE_PATH, step: "api-key", step_index: 1 },
          },
        ],
      );
      assert.deepEqual(
        migrateAdvanceEvents({ orchestration: false, currentStep: "velocity-import" }),
        [
          {
            name: "getting_started_step_completed",
            props: { path: MIGRATE_PATH, step: "import-state", step_index: 3 },
          },
        ],
      );
    },
  },
  {
    name: "the step into Done also sends completed",
    run: () => {
      assert.deepEqual(
        migrateAdvanceEvents({ orchestration: false, currentStep: "velocity-verify" }).map(
          (event) => event.name,
        ),
        ["getting_started_step_completed", "getting_started_completed"],
      );
      const withEngine = migrateAdvanceEvents({
        orchestration: true,
        currentStep: "velocity-orchestration",
      });
      assert.deepEqual(withEngine, [
        {
          name: "getting_started_step_completed",
          props: { path: MIGRATE_PATH, step: "orchestration", step_index: 5 },
        },
        { name: "getting_started_completed", props: { path: MIGRATE_PATH } },
      ]);
      assert.deepEqual(
        migrateAdvanceEvents({ orchestration: true, currentStep: "velocity-verify" }).map(
          (event) => event.name,
        ),
        ["getting_started_step_completed"],
      );
    },
  },
  {
    name: "the engine step reached by deep link counts as a step of the flow",
    run: () => {
      const events = migrateAdvanceEvents({
        orchestration: false,
        currentStep: "velocity-orchestration",
      });
      assert.equal(events[0]?.props.step_index, 5);
      assert.equal(events[1]?.name, "getting_started_completed");
    },
  },
  {
    name: "Done sends nothing",
    run: () => {
      assert.deepEqual(migrateAdvanceEvents({ orchestration: true, currentStep: "velocity-done" }), []);
      assert.deepEqual(migrateAdvanceEvents({ orchestration: false, currentStep: "velocity-done" }), []);
    },
  },
  {
    name: "every wizard step has a distinct event name",
    run: () => {
      const steps: WizardStep[] = getSteps(true);
      const names = steps.map((step) => MIGRATE_STEP_NAMES[step]);
      assert.equal(new Set(names).size, steps.length);
    },
  },
  {
    name: "the first API key is the only token the user owns",
    run: () => {
      assert.equal(isFirstApiKey([token("a", "u1")], "u1"), true);
      assert.equal(isFirstApiKey([token("a", "u1"), token("b", "u2"), token("c", "u3")], "u1"), true);
      assert.equal(isFirstApiKey([token("a", "u1"), token("b", "u1")], "u1"), false);
      assert.equal(isFirstApiKey([token("b", "u2")], "u1"), false);
      assert.equal(isFirstApiKey([], "u1"), false);
    },
  },
];

let failed = 0;
for (const t of tests) {
  try {
    t.run();
    console.log(`ok - ${t.name}`);
  } catch (e) {
    failed += 1;
    console.error(`not ok - ${t.name}`);
    console.error(e);
  }
}
if (failed > 0) process.exit(1);
