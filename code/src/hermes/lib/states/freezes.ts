import type { StateFreeze } from "@/lib/api/client";

/** A freeze with no workspace covers every workspace of its group. */
export function coversWorkspace(freeze: StateFreeze, workspace: string): boolean {
  return freeze.workspace == null || freeze.workspace === workspace;
}

/** The freezes of [freezes] that stand and cover [workspace], the freeze on the whole group first. */
export function standingFreezesFor(freezes: StateFreeze[], workspace: string): StateFreeze[] {
  return freezes
    .filter((freeze) => freeze.unfrozen_at == null && coversWorkspace(freeze, workspace))
    .sort((a, b) => Number(a.workspace != null) - Number(b.workspace != null));
}

/** The removed freezes of [freezes] that covered [workspace], the most recently removed first. */
export function removedFreezesFor(freezes: StateFreeze[], workspace: string): StateFreeze[] {
  return freezes
    .filter((freeze) => freeze.unfrozen_at != null && coversWorkspace(freeze, workspace))
    .sort((a, b) => (b.unfrozen_at ?? "").localeCompare(a.unfrozen_at ?? ""));
}

export function freezeScopeLabel(freeze: StateFreeze): string {
  return freeze.workspace == null ? "All workspaces" : `Workspace ${freeze.workspace}`;
}

/** What a card knows of the freezes of a group. [freezes] is null until a load succeeds. */
export interface FreezesView {
  freezes: StateFreeze[] | null;
  loadError: string | null;
}

export type FreezesEvent =
  | { type: "reset" }
  | { type: "loaded"; freezes: StateFreeze[] }
  | { type: "loadFailed"; message: string }
  | { type: "changed"; freeze: StateFreeze };

export const UNLOADED_FREEZES: FreezesView = { freezes: null, loadError: null };

/** [freezes] with [freeze] in place of the freeze of the same id, or added when there is none. */
export function mergeFreeze(freezes: StateFreeze[], freeze: StateFreeze): StateFreeze[] {
  return freezes.some((f) => f.id === freeze.id)
    ? freezes.map((f) => (f.id === freeze.id ? freeze : f))
    : [...freezes, freeze];
}

/**
 * A failed load keeps the freezes already known. A "changed" event carries the freeze that a
 * freeze or an unfreeze returned.
 */
export function reduceFreezes(view: FreezesView, event: FreezesEvent): FreezesView {
  switch (event.type) {
    case "reset":
      return UNLOADED_FREEZES;
    case "loaded":
      return { freezes: event.freezes, loadError: null };
    case "loadFailed":
      return { ...view, loadError: event.message };
    case "changed":
      return {
        ...view,
        freezes: view.freezes === null ? null : mergeFreeze(view.freezes, event.freeze),
      };
  }
}

/** Whether a freeze stands on [workspace]; null while no load has succeeded. */
export function frozenStatus(view: FreezesView, workspace: string): boolean | null {
  return view.freezes === null ? null : standingFreezesFor(view.freezes, workspace).length > 0;
}

interface ApiError {
  status?: number;
  body?: { id?: string; data?: string } | null;
}

/** A 404 or 409 on a freeze or an unfreeze: the freezes changed since the card loaded them. */
export function isStaleFreezeError(err: unknown): boolean {
  const { status } = (err ?? {}) as ApiError;
  return status === 404 || status === 409;
}

/** The message for a failed load of the freezes of a group. */
export function stateFreezesLoadErrorMessage(err: unknown): string {
  const { status } = (err ?? {}) as ApiError;
  if (status === 404) return "The group of this state was not found.";
  if (err instanceof TypeError) return "The freezes did not load. Refresh to try again.";
  return err instanceof Error ? err.message : "Failed to load freezes.";
}

/**
 * The message for a failed freeze or unfreeze, falling back to [fallback] when the throw carries
 * nothing to say.
 *
 * 403: the user lacks the freeze capability over the tenant of the group. 409: that scope is
 * already frozen, or the server says why the freeze cannot be set now. 404: the freeze was removed,
 * or the group has no state left. A network fault leaves the outcome unknown.
 */
export function stateFreezeErrorMessage(err: unknown, fallback: string): string {
  const { status, body } = (err ?? {}) as ApiError;
  if (status === 403) return "You need the freeze capability on this tenant.";
  if (status === 409 && body?.id !== "STATE_FROZEN_ALREADY" && body?.data) return body.data;
  if (status === 409) return "This scope is already frozen.";
  if (status === 404) return "No such freeze. It may have been removed already.";
  if (err instanceof TypeError)
    return "The request did not complete. Refresh to see whether the freeze changed.";
  return err instanceof Error ? err.message : fallback;
}
