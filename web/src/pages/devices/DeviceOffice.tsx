import { useState } from "react";
import { useNavigate } from "react-router";
import { Download, RefreshCw, Replace, Trash2, Wrench } from "lucide-react";
import { api } from "../../api/client";
import { useApi, useApiMutation } from "../../api/hooks";
import type { Device, Job, OfficeOptions, OfficeSoftwareInput, Package } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import { MenuButton, type MenuItem } from "../../components/Menu";
import { useToast } from "../../components/Toast";
import { Alert, Button, Card, InlineError, SelectField, Spinner } from "../../components/ui";
import { plural } from "../../lib/format";
import {
  buildOfficeActionInput,
  channelsFor,
  installedProductIds,
  OFFICE_ACTION_LABELS,
  OFFICE_ACTION_TEXT,
  officeSummary,
  type OfficeActionChoices,
} from "./deviceOfficeText";

type Action = OfficeActionChoices["action"];

/**
 * The Office row of a device's Software tab: what Click-to-Run Office is installed, and Update, Repair,
 * Change channel and Uninstall in a menu like the console's other row menus (ADR-0105). Each opens a small
 * dialog that says what it will do, then starts a software job.
 */
export function OfficeRow({ device, programs }: { device: Device; programs: Package[] }) {
  const [action, setAction] = useState<Action | null>(null);
  const s = officeSummary(programs);
  const items: MenuItem[] = [
    { id: "update", label: "Update", icon: <Download className="size-4" aria-hidden />, onSelect: () => setAction("update") },
    { id: "repair", label: "Repair", icon: <Wrench className="size-4" aria-hidden />, onSelect: () => setAction("repair") },
    { id: "change_channel", label: "Change channel…", icon: <Replace className="size-4" aria-hidden />, onSelect: () => setAction("change_channel") },
    { id: "uninstall", label: "Uninstall", icon: <Trash2 className="size-4" aria-hidden />, onSelect: () => setAction("uninstall") },
  ];
  return (
    <>
      <Card className="mb-3 flex flex-wrap items-center gap-x-4 gap-y-2">
        <div className="min-w-0 flex-1">
          <p className="text-xs font-medium uppercase tracking-wide text-muted">Microsoft Office</p>
          <p className="font-medium break-words">{s.title}</p>
          <p className="text-xs text-muted">
            Version <span className="font-mono">{s.version}</span>
            {s.bits && ` · ${s.bits}`}
          </p>
        </div>
        <MenuButton label={`Office actions for ${device.name}`} items={items} icon={<RefreshCw className="size-4" aria-hidden />}>
          Office actions
        </MenuButton>
      </Card>
      {action && <OfficeActionDialog device={device} programs={programs} action={action} onClose={() => setAction(null)} />}
    </>
  );
}

function OfficeActionDialog({ device, programs, action, onClose }: { device: Device; programs: Package[]; action: Action; onClose: () => void }) {
  const options = useApi<OfficeOptions>(action === "change_channel" ? "/software/office/options" : null, undefined, { staleTime: 60_000 });
  const title = `${OFFICE_ACTION_LABELS[action]} Office on ${device.name}`;
  return (
    <Dialog open onClose={onClose} size="md" title={title} description={OFFICE_ACTION_TEXT[action]}>
      {action === "change_channel" && options.isPending ? (
        <Spinner label="Loading channels…" className="p-8" />
      ) : (
        <ActionForm device={device} programs={programs} action={action} options={options.data} onClose={onClose} />
      )}
    </Dialog>
  );
}

function ActionForm({ device, programs, action, options, onClose }: {
  device: Device;
  programs: Package[];
  action: Action;
  options?: OfficeOptions;
  onClose: () => void;
}) {
  const toast = useToast();
  const navigate = useNavigate();
  const ids = options ? installedProductIds(programs, options) : [];
  const channels = options ? channelsFor(ids, options) : [];
  const volume = !!options && ids.some((id) => options.products.find((p) => p.id === id)?.licensing === "volume");
  const [channel, setChannel] = useState(channels[0]?.id ?? "");
  const [closeApps, setCloseApps] = useState(false);
  const [accept, setAccept] = useState(false);
  const [problem, setProblem] = useState("");
  const needsLicence = action === "update" || action === "change_channel";
  const unknown = action === "change_channel" && (ids.length === 0 || channels.length === 0);

  const start = useApiMutation((input: OfficeSoftwareInput) => api.post<Job>("/jobs/software", input), {
    invalidate: ["/jobs", "/job-runs"],
    onSuccess: (job) => {
      toast.success(`Started ${job.scriptName} on ${plural(job.total, "device")}.`);
      onClose();
      navigate(`/jobs/${job.id}`);
    },
  });

  function submit() {
    if (needsLicence && !accept) {
      setProblem("Accept Microsoft's licence terms to continue.");
      return;
    }
    setProblem("");
    start.mutate(buildOfficeActionInput({ action, deviceId: device.id, productIds: ids, channel, closeApps, acceptEula: accept, volume }));
  }

  return (
    <form
      className="flex flex-col gap-4 p-5"
      onSubmit={(e) => {
        e.preventDefault();
        submit();
      }}
    >
      {action === "change_channel" &&
        (unknown ? (
          <Alert tone="warn">EasyRMM does not recognise the Office installed here, so it cannot choose a channel for it. Reinstall it from Install Office.</Alert>
        ) : (
          <SelectField label="Channel" value={channel} onChange={(e) => setChannel(e.target.value)} hint="Where this Office gets its updates from now on.">
            {channels.map((c) => (
              <option key={c.id} value={c.id}>
                {c.name}
              </option>
            ))}
          </SelectField>
        ))}
      {action === "uninstall" && <Alert tone="danger">Everything Click-to-Run installed on {device.name} is removed.</Alert>}
      <label className="flex items-start gap-2 text-sm">
        <input type="checkbox" className="mt-0.5 size-4 shrink-0 accent-accent" checked={closeApps} onChange={(e) => setCloseApps(e.target.checked)} />
        Close open Office apps (unsaved work is lost)
      </label>
      {needsLicence && (
        <div>
          <label className="flex items-start gap-2 text-sm">
            <input type="checkbox" className="mt-0.5 size-4 shrink-0 accent-accent" checked={accept} onChange={(e) => setAccept(e.target.checked)} aria-invalid={problem ? true : undefined} />
            I accept Microsoft's licence terms for this computer.
          </label>
          {problem && (
            <p className="mt-1 text-xs text-danger" role="alert">
              {problem}
            </p>
          )}
        </div>
      )}
      <p className="text-xs text-muted">
        {action === "uninstall" || action === "repair"
          ? "If an Office app is open, the job stops with a note unless you choose to close it."
          : "The job page shows each step, and the Office version afterwards."}
      </p>
      {start.isError && <InlineError error={start.error} />}
      <div className="flex justify-end gap-2">
        <Button variant="secondary" type="button" onClick={onClose}>
          Cancel
        </Button>
        <Button type="submit" variant={action === "uninstall" ? "danger" : "primary"} disabled={unknown} loading={start.isPending}>
          {OFFICE_ACTION_LABELS[action]}
        </Button>
      </div>
    </form>
  );
}
