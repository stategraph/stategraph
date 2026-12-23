"use client";

import { useCallback, useEffect, useReducer, useState } from "react";
import { Snowflake } from "lucide-react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Label } from "@/components/ui/label";
import { Textarea } from "@/components/ui/textarea";
import { Timestamp } from "@/components/ui/timestamp";
import { useAuth } from "@/components/auth";
import { canFreezeInTenant } from "@/lib/api/capabilities";
import {
  createStateFreeze,
  deleteStateFreeze,
  listStateFreezes,
  type StateFreeze,
} from "@/lib/api/client";
import { track } from "@/lib/analytics";
import {
  freezeScopeLabel,
  frozenStatus,
  isStaleFreezeError,
  reduceFreezes,
  removedFreezesFor,
  standingFreezesFor,
  stateFreezeErrorMessage,
  stateFreezesLoadErrorMessage,
  UNLOADED_FREEZES,
} from "@/lib/states/freezes";

const HISTORY_SHOWN = 5;

type Scope = "workspace" | "group";

interface StateFreezesCardProps {
  groupId: string;
  workspace: string;
  /** The tenant of the state, whose freeze grant decides what the card offers. */
  tenantId?: string;
  /** Called with whether a freeze stands on this state; null while no load has succeeded. */
  onFrozenChange?: (frozen: boolean | null) => void;
}

function who(id: string, name?: string | null): string {
  return name ?? id;
}

export function StateFreezesCard({
  groupId,
  workspace,
  tenantId,
  onFrozenChange,
}: StateFreezesCardProps) {
  const { user } = useAuth();
  const mayFreeze = canFreezeInTenant(user?.capabilities, tenantId);
  const [view, dispatch] = useReducer(reduceFreezes, UNLOADED_FREEZES);
  const { freezes, loadError } = view;
  const [actionError, setActionError] = useState<string | null>(null);
  const [unfreezingId, setUnfreezingId] = useState<string | null>(null);
  const [confirming, setConfirming] = useState<StateFreeze | null>(null);

  const [dialogOpen, setDialogOpen] = useState(false);
  const [scope, setScope] = useState<Scope>("workspace");
  const [reason, setReason] = useState("");
  const [freezing, setFreezing] = useState(false);
  const [freezeError, setFreezeError] = useState<string | null>(null);

  const load = useCallback(async () => {
    try {
      dispatch({ type: "loaded", freezes: await listStateFreezes(groupId, true) });
    } catch (e) {
      dispatch({ type: "loadFailed", message: stateFreezesLoadErrorMessage(e) });
    }
  }, [groupId]);

  useEffect(() => {
    dispatch({ type: "reset" });
    setActionError(null);
    load();
  }, [load, workspace]);

  const frozen = frozenStatus(view, workspace);
  useEffect(() => {
    onFrozenChange?.(frozen);
  }, [frozen, onFrozenChange]);

  const standing = freezes ? standingFreezesFor(freezes, workspace) : [];
  const removed = freezes ? removedFreezesFor(freezes, workspace) : [];
  const groupFrozen = standing.some((l) => l.workspace == null);
  const workspaceFrozen = standing.some((l) => l.workspace === workspace);
  const canFreeze = mayFreeze && freezes !== null && !groupFrozen;

  const openDialog = () => {
    setScope(workspaceFrozen ? "group" : "workspace");
    setReason("");
    setFreezeError(null);
    setDialogOpen(true);
  };

  const handleFreeze = async () => {
    setFreezing(true);
    setFreezeError(null);
    try {
      const trimmed = reason.trim();
      const created = await createStateFreeze(groupId, {
        workspace: scope === "workspace" ? workspace : undefined,
        reason: trimmed === "" ? undefined : trimmed,
      });
      track("state_frozen", { scope });
      dispatch({ type: "changed", freeze: created });
      setDialogOpen(false);
      await load();
    } catch (e) {
      setFreezeError(stateFreezeErrorMessage(e, "Failed to freeze."));
      if (isStaleFreezeError(e)) await load();
    } finally {
      setFreezing(false);
    }
  };

  const handleUnfreeze = async (freeze: StateFreeze) => {
    setConfirming(null);
    setUnfreezingId(freeze.id);
    setActionError(null);
    try {
      const removedFreeze = await deleteStateFreeze(groupId, freeze.workspace ?? undefined);
      track("state_unfrozen", { scope: freeze.workspace == null ? "group" : "workspace" });
      dispatch({ type: "changed", freeze: removedFreeze });
      await load();
    } catch (e) {
      setActionError(stateFreezeErrorMessage(e, "Failed to unfreeze."));
      if (isStaleFreezeError(e)) await load();
    } finally {
      setUnfreezingId(null);
    }
  };

  const requestUnfreeze = (freeze: StateFreeze) => {
    if (freeze.workspace == null) setConfirming(freeze);
    else handleUnfreeze(freeze);
  };

  return (
    <Card>
      <CardHeader className="flex flex-row items-center justify-between">
        <CardTitle>Freezes</CardTitle>
        {canFreeze && (
          <Button variant="outline" size="sm" onClick={openDialog}>
            <Snowflake className="h-4 w-4" />
            Freeze
          </Button>
        )}
      </CardHeader>
      <CardContent>
        <div className="space-y-4">
          {loadError && (
            <div role="alert" className="text-sm text-[var(--sg-error)]">
              {loadError}
            </div>
          )}

          {freezes !== null && standing.length === 0 && (
            <div className="text-sm text-[var(--sg-text-dim)]">
              Not frozen. A freeze refuses every plan and apply that changes this state.
            </div>
          )}

          {standing.map((freeze) => (
            <div
              key={freeze.id}
              className="flex items-start justify-between gap-4 p-3 rounded-lg border border-[var(--sg-status-frozen-border)] bg-[var(--sg-status-frozen-bg)]"
            >
              <div className="flex items-start gap-2 min-w-0">
                <Snowflake className="h-4 w-4 mt-0.5 shrink-0 text-[var(--sg-status-frozen-text)]" />
                <div className="min-w-0">
                  <div className="text-sm font-medium text-[var(--sg-text)]">
                    {freezeScopeLabel(freeze)}
                  </div>
                  <div className="text-xs text-[var(--sg-text-dim)]">
                    Frozen by {who(freeze.created_by, freeze.created_by_name)} on{" "}
                    <Timestamp date={freeze.created_at} />
                  </div>
                  {freeze.reason && (
                    <div className="text-sm text-[var(--sg-text)] mt-1 break-words">
                      {freeze.reason}
                    </div>
                  )}
                </div>
              </div>
              {mayFreeze && (
                <Button
                  variant="outline"
                  size="sm"
                  onClick={() => requestUnfreeze(freeze)}
                  disabled={unfreezingId !== null}
                  aria-label={`Unfreeze ${freezeScopeLabel(freeze).toLowerCase()}`}
                >
                  {unfreezingId === freeze.id ? "Unfreezing..." : "Unfreeze"}
                </Button>
              )}
            </div>
          ))}

          {actionError && (
            <div role="alert" className="text-sm text-[var(--sg-error)]">
              {actionError}
            </div>
          )}

          {removed.length > 0 && (
            <div>
              <div className="text-sm text-[var(--sg-text-dim)] mb-2">Past freezes</div>
              <ul className="space-y-2">
                {removed.slice(0, HISTORY_SHOWN).map((freeze) => (
                  <li key={freeze.id} className="text-xs text-[var(--sg-text-dim)]">
                    <span className="text-[var(--sg-text)]">{freezeScopeLabel(freeze)}</span>. Frozen
                    by {who(freeze.created_by, freeze.created_by_name)} on{" "}
                    <Timestamp date={freeze.created_at} />, unfrozen by{" "}
                    {who(freeze.unfrozen_by ?? "", freeze.unfrozen_by_name)}
                    {freeze.unfrozen_at && (
                      <>
                        {" "}
                        on <Timestamp date={freeze.unfrozen_at} />
                      </>
                    )}
                    .
                    {freeze.reason && <> Reason: {freeze.reason}</>}
                  </li>
                ))}
              </ul>
              {removed.length > HISTORY_SHOWN && (
                <div className="text-xs text-[var(--sg-text-dim)] mt-2">
                  {removed.length - HISTORY_SHOWN} older not shown. Run{" "}
                  <span className="font-mono">stategraph states freezes --all</span> for all.
                </div>
              )}
            </div>
          )}
        </div>
      </CardContent>

      <Dialog open={dialogOpen} onOpenChange={(open) => !freezing && setDialogOpen(open)}>
        <DialogContent showCloseButton={false}>
          <DialogHeader>
            <DialogTitle>Freeze state</DialogTitle>
            <DialogDescription>
              A plan or apply that changes a frozen state is refused until the freeze is removed.
            </DialogDescription>
          </DialogHeader>

          <div className="flex flex-col gap-4">
            <fieldset className="flex flex-col gap-2">
              <legend className="text-sm text-[var(--sg-text-dim)] mb-1">Scope</legend>
              <label className="flex items-center gap-2 text-sm text-[var(--sg-text)]">
                <input
                  type="radio"
                  name="freeze-scope"
                  checked={scope === "workspace"}
                  disabled={workspaceFrozen}
                  onChange={() => setScope("workspace")}
                  className="accent-[var(--sg-accent)]"
                />
                <span>
                  This workspace (<span className="font-mono">{workspace}</span>)
                </span>
              </label>
              <label className="flex items-center gap-2 text-sm text-[var(--sg-text)]">
                <input
                  type="radio"
                  name="freeze-scope"
                  checked={scope === "group"}
                  disabled={groupFrozen}
                  onChange={() => setScope("group")}
                  className="accent-[var(--sg-accent)]"
                />
                <span>All workspaces in the group</span>
              </label>
            </fieldset>

            <div className="flex flex-col gap-2">
              <Label htmlFor="freeze-reason">Reason (optional)</Label>
              <Textarea
                id="freeze-reason"
                value={reason}
                onChange={(e) => setReason(e.target.value)}
                placeholder="Shown to anyone the freeze refuses"
                rows={3}
              />
            </div>

            {freezeError && (
              <div
                role="alert"
                className="p-2 rounded text-sm bg-[var(--sg-error)]/10 text-[var(--sg-error)] border border-[var(--sg-error)]"
              >
                {freezeError}
              </div>
            )}
          </div>

          <DialogFooter>
            <Button
              variant="outline"
              size="sm"
              onClick={() => setDialogOpen(false)}
              disabled={freezing}
            >
              Cancel
            </Button>
            <Button size="sm" onClick={handleFreeze} disabled={freezing}>
              {freezing ? "Freezing..." : "Freeze"}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog open={confirming !== null} onOpenChange={(open) => !open && setConfirming(null)}>
        <DialogContent showCloseButton={false}>
          <DialogHeader>
            <DialogTitle>Unfreeze all workspaces</DialogTitle>
            <DialogDescription>
              This removes the freeze on every workspace of the group, not only{" "}
              <span className="font-mono">{workspace}</span>.
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button variant="outline" size="sm" onClick={() => setConfirming(null)}>
              Cancel
            </Button>
            <Button size="sm" onClick={() => confirming && handleUnfreeze(confirming)}>
              Unfreeze all workspaces
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </Card>
  );
}
