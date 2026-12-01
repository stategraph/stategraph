/* Getting-started funnel events of the state import wizard at
   /migrate-stategraph/ (`path: "migrate"`) and of API key creation, in the
   form the GitHub, GitLab and orchestrate paths send them. */

import type { AccessTokenSummary } from "@/lib/api/client";
import type { GettingStartedEventName } from "@/lib/analytics";
import { getStepsForState, type WizardState, type WizardStep } from "./wizard-state";

export const MIGRATE_PATH = "migrate";

export interface GettingStartedEvent {
  name: GettingStartedEventName;
  props: Record<string, unknown>;
}

export const MIGRATE_STEP_NAMES: Record<WizardStep, string> = {
  "velocity-api-key": "api-key",
  "velocity-credentials": "configure-cli",
  "velocity-import": "import-state",
  "velocity-verify": "verify",
  "velocity-orchestration": "orchestration",
  "velocity-done": "done",
};

/** The events of moving forward from the current step: none on the last step. */
export function migrateAdvanceEvents(
  state: Pick<WizardState, "orchestration" | "currentStep">,
): GettingStartedEvent[] {
  const steps = getStepsForState(state);
  const index = steps.indexOf(state.currentStep);
  if (index < 0 || index >= steps.length - 1) return [];
  const events: GettingStartedEvent[] = [
    {
      name: "getting_started_step_completed",
      props: {
        path: MIGRATE_PATH,
        step: MIGRATE_STEP_NAMES[state.currentStep],
        step_index: index + 1,
      },
    },
  ];
  if (steps[index + 1] === "velocity-done") {
    events.push({ name: "getting_started_completed", props: { path: MIGRATE_PATH } });
  }
  return events;
}

/** Whether `userId` owns exactly one access token: the one just created. */
export function isFirstApiKey(tokens: AccessTokenSummary[], userId: string): boolean {
  return tokens.filter((token) => token.owner_id === userId).length === 1;
}
