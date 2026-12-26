import { useState } from "react";
import { Alert, TextField } from "../../../../../components/ui";
import { formatDateTime } from "../../../../../lib/format";
import { ActionDialog, Done } from "../ActionDialog";
import { OuPicker } from "../OuPicker";
import { confirmFor, useWinmod } from "../useWinmod";
import { PrincipalPicker } from "./PrincipalPicker";
import type { Gmsa, GmsaPrincipal } from "./types";

/** Service principal names as typed: separated by commas or spaces. */
const spnList = (text: string) => text.split(/[\s,]+/).filter(Boolean);
const SPN_LABEL = "Service principal names (optional), such as HTTP/web.example.com";

export function CreateGmsaDialog({ deviceId, domain, onClose }: { deviceId: string; domain: string; onClose: (changed: boolean) => void }) {
  const run = useWinmod(deviceId);
  const [name, setName] = useState("");
  const [dnsName, setDnsName] = useState("");
  const [allowed, setAllowed] = useState<GmsaPrincipal[]>([]);
  const [spns, setSpns] = useState("");
  const [days, setDays] = useState("30");
  const [elsewhere, setElsewhere] = useState(false);
  const [ou, setOu] = useState("");
  const interval = Number(days);
  return (
    <ActionDialog
      open
      title="Create a service account"
      description="Windows makes and changes its password by itself. Nobody sees it."
      verb="Create account"
      ready={name.trim() !== "" && allowed.length > 0 && Number.isInteger(interval) && interval >= 1 && interval <= 365 && (!elsewhere || ou !== "")}
      submit={() =>
        run(
          "gmsa_create",
          {
            name: name.trim(),
            allowed: allowed.map((a) => a.id).join(","),
            intervalDays: interval,
            ...(dnsName.trim() ? { dnsName: dnsName.trim() } : {}),
            ...(spnList(spns).length ? { spns: spnList(spns).join(",") } : {}),
            ...(elsewhere ? { ou } : {}),
          },
          confirmFor("gmsa_create", name.trim()),
        )
      }
      done={() => (
        <Done>
          The account was created. On each computer that uses it, set the service to sign in as {name.trim()}$ with no password.
        </Done>
      )}
      onClose={onClose}
    >
      <TextField label="Name (up to 15 characters)" value={name} onChange={(e) => setName(e.target.value)} maxLength={15} autoComplete="off" />
      <TextField
        label="DNS host name (optional)"
        placeholder={`${name.trim() || "name"}.${domain}`}
        value={dnsName}
        onChange={(e) => setDnsName(e.target.value)}
        maxLength={253}
        autoComplete="off"
      />
      <PrincipalPicker deviceId={deviceId} value={allowed} onChange={setAllowed} />
      <TextField label={SPN_LABEL} value={spns} onChange={(e) => setSpns(e.target.value)} autoComplete="off" />
      <TextField label="Change the password every (days); this cannot be changed later" type="number" min={1} max={365} value={days} onChange={(e) => setDays(e.target.value)} />
      <label className="flex items-center gap-2 text-sm">
        <input type="checkbox" checked={elsewhere} onChange={(e) => setElsewhere(e.target.checked)} />
        Put it somewhere other than Managed Service Accounts
      </label>
      {elsewhere && <OuPicker deviceId={deviceId} value={ou} onChange={setOu} />}
    </ActionDialog>
  );
}

export function EditGmsaDialog({ deviceId, account, onClose }: { deviceId: string; account: Gmsa; onClose: (changed: boolean) => void }) {
  const run = useWinmod(deviceId);
  const known = account.allowed.filter((a) => a.id !== "");
  const [allowed, setAllowed] = useState<GmsaPrincipal[]>(known);
  const [spns, setSpns] = useState(account.spns.join(", "));
  const allowedChanged = allowed.map((a) => a.id).sort().join() !== known.map((a) => a.id).sort().join();
  const spnsChanged = spnList(spns).join() !== account.spns.join();
  const lost = account.allowed.filter((a) => a.id === "");
  return (
    <ActionDialog
      open
      title={`Change ${account.name}`}
      description="Whoever may use the account can act as it."
      verb="Save changes"
      confirmWord={account.name}
      ready={(allowedChanged || spnsChanged) && allowed.length > 0}
      submit={() =>
        run(
          "gmsa_update",
          {
            id: account.id,
            ...(allowedChanged ? { allowed: allowed.map((a) => a.id).join(",") } : {}),
            ...(spnsChanged ? { spns: spnList(spns).join(",") } : {}),
          },
          confirmFor("gmsa_update", account.id),
        )
      }
      done={() => <Done>The account was changed. A computer added now may need a restart before it can use it.</Done>}
      onClose={onClose}
    >
      {lost.length > 0 && allowedChanged && (
        <Alert tone="warn">Saving also removes what the directory could not find: {lost.map((a) => a.name).join(", ")}.</Alert>
      )}
      <PrincipalPicker deviceId={deviceId} value={allowed} onChange={setAllowed} />
      <TextField label={SPN_LABEL} value={spns} onChange={(e) => setSpns(e.target.value)} autoComplete="off" />
    </ActionDialog>
  );
}

export function DeleteGmsaDialog({ deviceId, account, onClose }: { deviceId: string; account: Gmsa; onClose: (changed: boolean) => void }) {
  const run = useWinmod(deviceId);
  return (
    <ActionDialog
      open
      title={`Delete ${account.name}`}
      verb="Delete account"
      danger
      confirmWord={account.name}
      submit={() => run("gmsa_delete", { id: account.id }, confirmFor("gmsa_delete", account.id))}
      done={() => <Done>The account was deleted.</Done>}
      onClose={onClose}
    >
      <Alert tone="warn">Every service and scheduled task that signs in as {account.name}$ stops working when it next signs in.</Alert>
    </ActionDialog>
  );
}

export function CreateKdsKeyDialog({ deviceId, forest, onClose }: { deviceId: string; forest: string; onClose: (changed: boolean) => void }) {
  const run = useWinmod(deviceId);
  return (
    <ActionDialog<{ usableAt: string | null }>
      open
      title="Create the KDS root key"
      verb="Create key"
      confirmWord={forest}
      submit={() => run("gmsa_kds_create", { forest }, confirmFor("gmsa_kds_create", forest))}
      done={(r) => (
        <Done>The key was created{r.data?.usableAt ? ` and can be used from ${formatDateTime(r.data.usableAt)}` : ""}.</Done>
      )}
      onClose={onClose}
    >
      <Alert tone="warn">
        This is made once for the whole forest, every domain in it. Domain controllers use the key to make the passwords of service accounts.
        It can be used 10 hours from now, so that every domain controller has received it first.
      </Alert>
    </ActionDialog>
  );
}
