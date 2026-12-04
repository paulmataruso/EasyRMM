import { useEffect, useState } from "react";
import { api, fieldError } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { PatchActionResult, RestartPlan } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { Alert, Button, ErrorState, InlineError, Spinner, TextareaField, TextField } from "../../components/ui";
import { plural } from "../../lib/format";
import { PATCH_KEYS, useOutcome, type PatchTarget } from "./PatchDialogs";
import { PlanLists, ServerTicks, splitPlan } from "./RestartFields";

/**
 * Restarts chosen devices now, outside the patch policy's restart rules, whether or not a restart is pending. People
 * signed in see a countdown, as for the policy's restarts. Needs patch.force_restart, a reason and a tick; the server
 * writes its own audit record.
 */
export function ForceRestartDialog({ open, onClose, devices, onDone }: {
  open: boolean;
  onClose: () => void;
  devices: PatchTarget[];
  onDone?: () => void;
}) {
  const outcome = useOutcome();
  const [reason, setReason] = useState("");
  const [countdown, setCountdown] = useState(5);
  const [sure, setSure] = useState(false);
  const [confirmed, setConfirmed] = useState<Set<string>>(new Set());
  const ids = devices.map((d) => d.id);
  const key = ids.join(",");
  const plan = useApiMutation((deviceIds: string[]) => api.post<RestartPlan>("/patching/restart/plan", { deviceIds, condition: "Always" }));
  const restart = useApiMutation((body: object) => api.post<PatchActionResult>("/patching/restart/force", body), {
    invalidate: PATCH_KEYS,
    onSuccess: (r) => {
      outcome.report("Restart requested", r);
      onClose();
      onDone?.();
    },
  });
  const { mutate: planNow, reset: resetPlan } = plan;
  const { reset: resetRestart } = restart;
  useEffect(() => {
    if (!open) {
      setReason("");
      setCountdown(5);
      setSure(false);
      setConfirmed(new Set());
      resetPlan();
      return;
    }
    resetRestart();
    planNow(key.split(","));
  }, [open, key, planNow, resetPlan, resetRestart]);

  const { servers, others, skipped } = splitPlan(plan.data);
  const chosenServers = servers.filter((c) => confirmed.has(c.deviceId));
  const sending = [...others, ...chosenServers];
  const where = devices.length === 1 ? devices[0]!.name : plural(devices.length, "device");
  const badCountdown = !Number.isInteger(countdown) || countdown < 1 || countdown > 60;
  return (
    <>
      <Dialog
        open={open}
        onClose={onClose}
        title={`Restart ${where} now?`}
        description="This restarts the computers now, even when no restart is pending and whatever the patch policy's restart rules say."
        footer={
          <>
            <Button onClick={onClose} disabled={restart.isPending}>
              Cancel
            </Button>
            <Button
              variant="danger"
              loading={restart.isPending}
              disabled={!plan.data || sending.length === 0 || !sure || reason.trim() === "" || badCountdown}
              onClick={() =>
                restart.mutate({
                  deviceIds: sending.map((c) => c.deviceId),
                  confirmServers: chosenServers.length > 0 ? chosenServers.map((c) => c.deviceId) : undefined,
                  countdownMinutes: countdown,
                  reason: reason.trim(),
                  confirm: sure,
                })
              }
            >
              {sending.length === 0 ? "Restart now" : `Restart ${plural(sending.length, "device")} now`}
            </Button>
          </>
        }
      >
        <div className="space-y-4">
          {plan.isPending || plan.isIdle ? (
            <Spinner />
          ) : plan.isError ? (
            <ErrorState error={plan.error} onRetry={() => planNow(ids)} compact />
          ) : (
            <>
              <ServerTicks
                servers={servers}
                confirmed={confirmed}
                onChange={setConfirmed}
                note="A restart interrupts everyone using the server. Servers you leave unticked are left out."
              />
              <PlanLists servers={servers} others={others} skipped={skipped} />
              {servers.length + others.length > 0 && (
                <>
                  <Alert tone="warn" title="People signed in are warned">
                    They see a countdown before the computer restarts, and unsaved work is lost when it does. Choose how long it runs.
                  </Alert>
                  <TextField
                    label="Countdown in minutes (1 to 60)"
                    type="number"
                    min={1}
                    max={60}
                    value={countdown}
                    onChange={(e) => setCountdown(Number(e.target.value))}
                  />
                  <TextareaField
                    label="Why"
                    required
                    rows={3}
                    value={reason}
                    onChange={(e) => setReason(e.target.value)}
                    maxLength={500}
                    error={fieldError(restart.error, "reason")}
                  />
                  <label className="flex items-start gap-2 text-sm">
                    <input type="checkbox" className="mt-0.5 size-4 accent-accent" checked={sure} onChange={(e) => setSure(e.target.checked)} />
                    <span>I confirm that {plural(sending.length || devices.length, "computer")} restart now, outside the patch policy.</span>
                  </label>
                </>
              )}
            </>
          )}
          <InlineError error={restart.error} fields={["reason"]} />
        </div>
      </Dialog>
      {outcome.dialog}
    </>
  );
}
