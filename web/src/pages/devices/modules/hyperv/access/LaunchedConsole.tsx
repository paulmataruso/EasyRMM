import { useCallback, useMemo, useRef, useState, type ReactNode } from "react";
import { useSearchParams } from "react-router";
import { MonitorOff } from "lucide-react";
import { useApi } from "../../../../../api/hooks";
import { useAuth } from "../../../../../auth/AuthContext";
import { Alert, Button, Spinner } from "../../../../../components/ui";
import type { CloseInfo } from "../../../../../remote/guac/closeCodes";
import { AccountChooser } from "../../../AccountChooser";
import { inSessionWindow } from "../../../sessionWindow";
import type { Candidate, Purpose } from "../credentials/accounts";
import { useHostGuests } from "../links/links";
import { AccountPrompt } from "./AccountPrompt";
import { ConsoleSessionPage, type OpenedSession } from "./ConsoleSessionPage";
import { SESSION_KINDS, type SessionKind } from "./contract.gen";
import { TakeOverWarning } from "./SessionNotices";
import { isTempFallback } from "./tempAccount";
import { useLaunch } from "./useLaunch";
import { OPENING_TEXT } from "./useOpenSession";

/** The address of a one-click session's window: the viewer's route with `open=1` and no session yet. */
export const LAUNCH_SESSION_ID = "new";

/**
 * The route of the viewer window: a window opened with a ticket shows that session (ConsoleSessionPage), a window opened with
 * `open=1` makes its own (LaunchedConsole). The ticket never travels through the opener, and the account prompt, when one is
 * needed, is in the window itself.
 */
export function ConsoleRoute() {
  const [params] = useSearchParams();
  const hasTicket = new URLSearchParams(window.location.hash.replace(/^#/, "")).has("ticket");
  return params.get("open") === "1" && !hasTicket ? <LaunchedConsole /> : <ConsoleSessionPage />;
}

/**
 * The session's window when the window itself opens the session: one click and no dialog. A remote desktop with saved accounts
 * asks which one first (ADR-0126), a console only when there is more than one; a prompt for typing comes when nothing applies.
 */
export function LaunchedConsole() {
  const [params] = useSearchParams();
  const { can } = useAuth();
  const kindParam = params.get("kind") ?? "";
  const kind: SessionKind | null = (SESSION_KINDS as readonly string[]).includes(kindParam) ? (kindParam as SessionKind) : null;
  const device = params.get("device") ?? "";
  const vmId = params.get("vmId") ?? "";
  const vmName = params.get("vm") ?? "the virtual machine";
  const host = params.get("host") ?? "";
  const guests = useHostGuests(device, kind === "guest_rdp" && device !== "");
  const guestId = guests.data?.items.find((g) => g.vmId === vmId && g.linkState === "linked")?.guest?.id ?? null;
  const target = useMemo(() => ({ kind, device, vmId, saveDeviceId: kind === "console" ? device : guestId }), [kind, device, vmId, guestId]);
  const valid = kind !== null && device !== "" && vmId !== "";
  // The saved accounts that apply: the host's for a console, the linked computer's for a remote desktop.
  const purpose: Purpose = kind === "console" ? "host" : "guest";
  const accountsOf = kind === "console" ? device : guestId;
  const resolved = useApi<{ candidates: Candidate[] }>(valid && accountsOf ? `/devices/${accountsOf}/saved-accounts/resolve?purpose=${purpose}` : null);
  const candidates = resolved.data?.candidates ?? [];
  // A console stays one click unless there is something to choose between; a remote desktop asks as soon as one is saved.
  const choose = candidates.length > (kind === "console" ? 1 : 0);
  const known = (kind !== "guest_rdp" || !guests.isPending) && (!accountsOf || !resolved.isPending);
  const launch = useLaunch(target, valid && known && !choose);
  const popup = inSessionWindow();
  const { state } = launch;

  const { ask, run, reset, chosen } = launch;
  // Open again: with the account chosen here, or the question again when one was typed and there are saved ones to choose.
  const again = () => (choose && !chosen() ? reset() : void run());
  const another = () => (choose ? reset() : ask());
  // An enhanced session that ended before it opened (the guest has no Remote Desktop, or is not signed in to it): the basic session
  // opens once in its place, with no click.
  const [fellBack, setFellBack] = useState(false);
  const enhancedFailed = useRef(false);
  const onEnded = useCallback(
    (info: CloseInfo, opened: boolean) => {
      if (enhancedFailed.current && !opened && !info.refusal && kind === "console") {
        enhancedFailed.current = false;
        setFellBack(true);
        void run(undefined, { basic: true });
        return;
      }
      // The host would not make the temporary account, or would not take the account: ask for one in this window.
      if (info.refusal && (isTempFallback(info.refusal) || info.refusal === "host_auth_failed")) ask(info.message);
    },
    [ask, run, kind],
  );

  if (!kind || !device || !vmId) {
    return (
      <Frame host={host} title="Cannot open this session" popup={popup}>
        <Stop>This link is not a session of a virtual machine. Open it again from the virtual machine's menu.</Stop>
      </Frame>
    );
  }
  if (state.name === "ready") {
    const opened: OpenedSession = { sessionId: state.result.sessionId, streamPath: state.result.streamPath, ticket: state.result.ticket, endsAt: state.result.endsAt, mode: state.result.mode };
    enhancedFailed.current = state.result.mode === "enhanced" && !fellBack;
    const actions = (
      <>
        <Button onClick={again}>Try again</Button>
        <Button variant="ghost" onClick={another}>
          Use another account
        </Button>
      </>
    );
    return <ConsoleSessionPage key={opened.sessionId} launched={opened} onEnded={onEnded} endedActions={actions} fellBack={fellBack} />;
  }
  return (
    <Frame host={host} title={state.name === "prompt" || (state.name === "idle" && known && choose) ? `Sign in to ${vmName}` : `Connecting to ${vmName}`} popup={popup}>
      {state.name === "prompt" ? (
        <AccountPrompt kind={kind} notice={state.notice} canSave={target.saveDeviceId !== null && can("device.rdp_credentials.save")} onSubmit={(a) => void launch.run(a)} />
      ) : state.name === "takeover" ? (
        <div className="mx-auto flex h-full max-w-md items-center p-4">
          <TakeOverWarning
            result={state.result}
            onOpen={launch.proceed}
            onCancel={() => launch.decline("Nothing was opened.")}
            onExpired={() => launch.decline("That took too long, so the console was not opened.")}
          />
        </div>
      ) : state.name === "failed" ? (
        <Stop
          actions={
            <Button variant="primary" onClick={again}>
              Try again
            </Button>
          }
        >
          {state.message}
        </Stop>
      ) : state.name === "idle" && known && choose && accountsOf ? (
        <AccountChooser
          candidates={candidates}
          deviceId={accountsOf}
          purpose={purpose}
          typeHint="This window asks for the user name and password."
          onSaved={(savedId) => void launch.run(undefined, { savedId })}
          onTyped={() => launch.ask()}
        />
      ) : (
        <div className="flex h-full flex-col items-center justify-center gap-2">
          <Spinner label={`Connecting to ${vmName}…`} />
          <p className="text-sm text-muted" role="status">
            {OPENING_TEXT}
          </p>
        </div>
      )}
    </Frame>
  );
}

function Frame({ host, title, popup, children }: { host: string; title: string; popup: boolean; children: ReactNode }) {
  return (
    <div className="flex h-full flex-col bg-canvas">
      <header className="flex h-12 shrink-0 items-center gap-2 border-b border-line bg-surface px-3">
        <h1 className="min-w-0 flex-1 truncate text-sm font-medium">
          {title}
          {host && <span className="text-muted"> on {host}</span>}
        </h1>
        {popup && (
          <Button size="sm" onClick={() => window.close()} title="Close this window">
            Close
          </Button>
        )}
      </header>
      <div className="min-h-0 flex-1">{children}</div>
    </div>
  );
}

function Stop({ children, actions }: { children: ReactNode; actions?: ReactNode }) {
  return (
    <div className="flex h-full items-center justify-center">
      <div className="flex max-w-md flex-col items-center gap-2 px-4 text-center">
        <MonitorOff className="size-8 text-subtle" aria-hidden />
        <Alert tone="warn">{children}</Alert>
        {actions && <div className="mt-2 flex gap-2">{actions}</div>}
      </div>
    </div>
  );
}
