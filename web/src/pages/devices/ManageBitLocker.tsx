// BitLocker's other actions from the console, and the rotation of a recovery key (ADR-0081, amended 2026-12-12):
// suspend, resume, turn off, add or replace the recovery password, and back it up to AD DS or Entra ID. Each changes
// a customer's computer or its keys, so each asks for the computer's name typed out and, through the API client, a
// fresh step-up, and each is recorded. No action shows a key: a recovery password the agent makes is sealed on the
// computer and verified by the keystore before anything else changes.
import { useRef, useState, type FormEvent } from "react";
import { SlidersHorizontal } from "lucide-react";
import { api, ApiError } from "../../api/client";
import type { WinmodResult, WinmodRun } from "../../api/types";
import { Dialog } from "../../components/Dialog";
import {
  Alert,
  Button,
  InlineError,
  SelectField,
  TextField,
} from "../../components/ui";
import { ENABLE_FAILURES } from "./EnableBitLocker";

const FINISHED = new Set([
  "succeeded",
  "failed",
  "timed_out",
  "canceled",
  "expired",
  "lost",
]);
const POLL_MS = 2_000;
const GIVE_UP_MS = 15 * 60 * 1000;
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

export type ManageAction =
  | "suspend"
  | "resume"
  | "decrypt"
  | "add"
  | "replace"
  | "backup_adds"
  | "backup_entra"
  | "rotate";

interface ActionInfo {
  label: string;
  /** What the action does, in a sentence the person reads before confirming. */
  help: string;
  /** The winmod action, or null for the rotation request. */
  action: string | null;
  params: Record<string, string | number>;
  done: string;
}

export const ACTIONS: Record<ManageAction, ActionInfo> = {
  suspend: {
    label: "Suspend protection",
    help: "BitLocker stops checking the computer at start, for the restarts you choose, then turns itself on again. The disk stays encrypted. Use it for a firmware or BIOS update.",
    action: "bitlocker.suspend",
    params: {},
    done: "BitLocker is suspended.",
  },
  resume: {
    label: "Resume protection",
    help: "BitLocker checks the computer at start again.",
    action: "bitlocker.resume",
    params: {},
    done: "BitLocker protection is on again.",
  },
  decrypt: {
    label: "Turn off BitLocker (decrypt)",
    help: "The disk is decrypted in the background and its recovery keys stop mattering. Anyone with the disk can then read it.",
    action: "bitlocker.decrypt",
    params: {},
    done: "Decryption started. It continues in the background.",
  },
  add: {
    label: "Add a recovery password",
    help: "The agent adds a second recovery password, seals it to your organization’s key and sends it; the keystore verifies it. The existing ones stay.",
    action: "bitlocker.recovery",
    params: { mode: "add" },
    done: "A new recovery password was escrowed and verified.",
  },
  replace: {
    label: "Replace the recovery password",
    help: "The agent adds a new recovery password, escrows and verifies it, and only then removes the old one. A volume is never without a verified key.",
    action: "bitlocker.recovery",
    params: { mode: "replace" },
    done: "The recovery password was replaced; the new one is escrowed and verified.",
  },
  backup_adds: {
    label: "Back up to AD DS",
    help: "Windows copies the recovery password to Active Directory (the computer must be a domain member).",
    action: "bitlocker.backup",
    params: { target: "adds" },
    done: "The recovery password was backed up to AD DS.",
  },
  backup_entra: {
    label: "Back up to Entra ID",
    help: "Windows copies the recovery password to Entra ID (the computer must be joined to it).",
    action: "bitlocker.backup",
    params: { target: "entra" },
    done: "The recovery password was backed up to Entra ID.",
  },
  rotate: {
    label: "Rotate the recovery key",
    help: "The agent adds a new key, the keystore verifies it, and only then is the old one removed. It starts at the agent’s next report, within the hour.",
    action: null,
    params: {},
    done: "The rotation was requested. The agent starts it at its next report.",
  },
};

/** What the new refusals of the agent say to a person. Nothing was changed unless the text says so. */
export const MANAGE_FAILURES: Record<string, string> = {
  ...ENABLE_FAILURES,
  not_encrypted: "BitLocker is not on this volume. Nothing was changed.",
  already_decrypting:
    "This volume is already being decrypted. Nothing was changed.",
  not_joined:
    "This computer is not a member of the directory to back up to. Nothing was changed.",
  no_recovery_password:
    "This volume has no recovery password to back up. Add one first. Nothing was changed.",
  backup_failed:
    "A recovery password could not be backed up. Check that the computer can reach the directory and that its policy allows the backup.",
  change_failed: "Windows refused the change.",
};

export function ManageBitLocker({
  deviceId,
  deviceName,
  volume,
  mount,
  kind,
  protection,
  actions,
  onDone,
}: {
  deviceId: string;
  deviceName: string;
  volume: string;
  mount: string;
  kind: "bitlocker" | "luks";
  /** "off" when BitLocker is suspended: Resume is offered then, and Suspend otherwise. */
  protection?: string;
  /** Which actions this computer allows; defaults to what the volume's kind has. */
  actions?: ManageAction[];
  onDone?: () => void;
}) {
  const [open, setOpen] = useState(false);
  const offered: ManageAction[] =
    actions ??
    (kind === "luks"
      ? ["rotate"]
      : [
          protection === "off" ? "resume" : "suspend",
          "replace",
          "add",
          "backup_adds",
          "backup_entra",
          "decrypt",
        ]);
  return (
    <>
      <Button
        size="sm"
        variant="secondary"
        icon={<SlidersHorizontal className="size-3.5" aria-hidden />}
        onClick={() => setOpen(true)}
        aria-label={`Manage encryption of ${mount || volume}`}
      >
        Manage
      </Button>
      {open && (
        <ManageDialog
          deviceId={deviceId}
          deviceName={deviceName}
          volume={volume}
          mount={mount}
          offered={offered}
          onClose={() => {
            setOpen(false);
            onDone?.();
          }}
        />
      )}
    </>
  );
}

type Phase =
  | { kind: "form" }
  | { kind: "running"; status: string }
  | { kind: "done"; text: string }
  | { kind: "refused"; message: string };

function ManageDialog({
  deviceId,
  deviceName,
  volume,
  mount,
  offered,
  onClose,
}: {
  deviceId: string;
  deviceName: string;
  volume: string;
  mount: string;
  offered: ManageAction[];
  onClose: () => void;
}) {
  const [choice, setChoice] = useState<ManageAction>(offered[0] ?? "rotate");
  const [reboots, setReboots] = useState("1");
  const [typed, setTyped] = useState("");
  const [phase, setPhase] = useState<Phase>({ kind: "form" });
  const [error, setError] = useState<unknown>(null);
  const gone = useRef(false);
  const info = ACTIONS[choice];
  const rebootsOk =
    choice !== "suspend" || (/^[0-9]{1,2}$/.test(reboots) && Number(reboots) <= 15);
  // The server compares the name trimmed and ignoring case; the button follows the same rule.
  const matches =
    typed.trim().length > 0 &&
    typed.trim().toLowerCase() === deviceName.trim().toLowerCase() &&
    rebootsOk;
  const running = phase.kind === "running";

  async function run() {
    setError(null);
    setPhase({ kind: "running", status: "queued" });
    try {
      if (info.action === null) {
        // A rotation request (BitLocker or LUKS): the server marks the key due and the agent follows.
        await api.post(`/devices/${deviceId}/escrow/rotate`, { volume });
        setPhase({ kind: "done", text: info.done });
        return;
      }
      const params: Record<string, string | number> = {
        computer: typed.trim(),
        volume: mount,
        ...info.params,
        ...(choice === "suspend" ? { reboots: Number(reboots) } : {}),
      };
      const started = await api.post<WinmodRun>(
        `/devices/${deviceId}/winmod/${info.action}`,
        { params, confirm: `${info.action}:${typed.trim()}` },
      );
      const until = Date.now() + GIVE_UP_MS;
      for (;;) {
        if (gone.current) return;
        const r = await api.get<WinmodResult>(`/winmod/runs/${started.runId}`);
        if (r.ok === true) {
          setPhase({ kind: "done", text: info.done });
          return;
        }
        if (r.ok === false) {
          setPhase({
            kind: "refused",
            message:
              (r.failure?.code && MANAGE_FAILURES[r.failure.code]) ||
              r.failure?.message ||
              "The action did not finish.",
          });
          return;
        }
        if (FINISHED.has(r.status)) {
          setPhase({
            kind: "refused",
            message: r.error ?? `The action ended as ${r.status}.`,
          });
          return;
        }
        if (Date.now() > until) {
          setPhase({
            kind: "refused",
            message:
              "The computer did not answer in time. Look at it again before trying once more.",
          });
          return;
        }
        setPhase({ kind: "running", status: r.status });
        await sleep(POLL_MS);
      }
    } catch (e) {
      setError(e);
      setPhase({ kind: "form" });
    }
  }

  function submit(e: FormEvent) {
    e.preventDefault();
    if (matches) void run();
  }

  const close = () => {
    gone.current = true;
    onClose();
  };
  return (
    <Dialog
      open
      onClose={close}
      title="Manage encryption"
      description={`${deviceName}, ${mount || volume}. This changes the computer or its keys and is recorded.`}
      size="md"
    >
      {phase.kind === "done" ? (
        <div className="flex flex-col gap-3">
          <Alert tone="ok" title="Done">
            {phase.text}
          </Alert>
          <div className="flex justify-end">
            <Button onClick={close}>Done</Button>
          </div>
        </div>
      ) : (
        <form
          onSubmit={submit}
          className="flex flex-col gap-3"
          aria-label="Manage encryption"
        >
          <SelectField
            label="Action"
            value={choice}
            onChange={(e) => setChoice(e.target.value as ManageAction)}
            disabled={running}
          >
            {offered.map((a) => (
              <option key={a} value={a}>
                {ACTIONS[a].label}
              </option>
            ))}
          </SelectField>
          <p className="text-sm text-muted">{info.help} This asks for your second factor.</p>
          {choice === "suspend" && (
            <TextField
              label="Restarts to stay suspended (0 to 15; 0 until resumed)"
              inputMode="numeric"
              value={reboots}
              onChange={(e) => setReboots(e.target.value)}
              disabled={running}
              error={rebootsOk ? undefined : "Enter a number from 0 to 15."}
            />
          )}
          <TextField
            label={`Type the computer’s name to confirm: ${deviceName}`}
            value={typed}
            onChange={(e) => setTyped(e.target.value)}
            autoComplete="off"
            disabled={running}
          />
          {phase.kind === "refused" && (
            <Alert tone="danger">{phase.message}</Alert>
          )}
          {running && (
            <Alert tone="info">
              Working on {deviceName} ({phase.status}). A new recovery password
              waits for the keystore’s check and can take a minute or two.
            </Alert>
          )}
          {error instanceof ApiError || error instanceof Error ? (
            <Alert tone="danger">{error.message}</Alert>
          ) : (
            <InlineError error={error} />
          )}
          <div className="flex justify-end gap-2">
            <Button type="button" variant="secondary" onClick={close}>
              Cancel
            </Button>
            <Button type="submit" loading={running} disabled={!matches}>
              {info.label}
            </Button>
          </div>
        </form>
      )}
    </Dialog>
  );
}
