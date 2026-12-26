import { useEffect, useState } from "react";
import { Alert, Button, Input, Segmented, TextField } from "../../../../../components/ui";
import { ActionDialog, Done } from "../ActionDialog";
import type { GroupPage, UserPage } from "../types";
import { confirmFor, useWinmod } from "../useWinmod";
import { fromDraft, NEW_POLICY, SETTINGS, settingsOf, settingText, toDraft, type Draft } from "./settings";
import type { DefaultChanged, FinePolicy, GroupPolicyNote, Policies, PolicySettings, PolicySubject } from "./types";

/** Said wherever the domain's policy can be changed while a Group Policy sets it too. */
export function GroupPolicyWarning({ note }: { note: GroupPolicyNote }) {
  if (note.state === "none") return null;
  return (
    <Alert tone="warn">
      {note.state === "sets"
        ? `Group Policy (${note.names.join(", ")}) also sets this policy and puts its own values back, usually within a few hours. To make a change last, change it in that Group Policy.`
        : "Whether a Group Policy also sets this policy could not be checked. If one does, it puts its own values back."}
    </Alert>
  );
}

function Fields({ draft, onChange }: { draft: Draft; onChange: (d: Draft) => void }) {
  return (
    <div className="grid grid-cols-1 gap-3 sm:grid-cols-2">
      {SETTINGS.map((f) =>
        "max" in f ? (
          <TextField
            key={f.key}
            label={f.label}
            type="number"
            min={0}
            max={f.max}
            hint={f.hint}
            value={String(draft[f.key])}
            onChange={(e) => onChange({ ...draft, [f.key]: e.target.value })}
          />
        ) : (
          <label key={f.key} className="flex items-center gap-2 text-sm">
            <input type="checkbox" checked={draft[f.key] === true} onChange={(e) => onChange({ ...draft, [f.key]: e.target.checked })} /> {f.label}
          </label>
        ),
      )}
    </div>
  );
}

function Changes({ before, after }: { before: PolicySettings; after: PolicySettings }) {
  const changed = SETTINGS.filter(({ key }) => before[key] !== after[key]);
  if (changed.length === 0) return <p className="text-sm text-muted">Nothing is changed.</p>;
  return (
    <ul aria-label="Changes" className="flex flex-col gap-1 text-sm">
      {changed.map(({ key, label }) => (
        <li key={key}>
          {label}: <span className="text-muted">{settingText(key, before)}</span> to <strong>{settingText(key, after)}</strong>
        </li>
      ))}
    </ul>
  );
}

/** Change the domain's own policy: the changes are shown, the domain's name is typed, and the step-up is asked for. */
export function DefaultPolicyDialog({ deviceId, policies, onClose }: { deviceId: string; policies: Policies; onClose: (c: boolean) => void }) {
  const run = useWinmod(deviceId);
  const [before] = useState(() => settingsOf(policies.default));
  const [draft, setDraft] = useState(() => toDraft(before));
  const read = fromDraft(draft);
  const after = "settings" in read ? read.settings : null;
  const changed = after !== null && SETTINGS.some(({ key }) => before[key] !== after[key]);
  return (
    <ActionDialog<DefaultChanged>
      open
      title={`Change the password policy of ${policies.domain}`}
      description={`This is for every account in ${policies.domain} that has no policy of its own.`}
      verb="Change policy"
      danger
      ready={changed}
      confirmWord={policies.domain}
      submit={() => run<DefaultChanged>("lockout_policy_default_set", { domain: policies.domain, ...after }, confirmFor("lockout_policy_default_set", policies.domain))}
      done={(r) => (
        <div className="flex flex-col gap-3">
          <Done>The policy was changed.</Done>
          {r.data && <Changes before={r.data.before} after={r.data.after} />}
          {r.data && <GroupPolicyWarning note={r.data.groupPolicy} />}
        </div>
      )}
      onClose={onClose}
    >
      <GroupPolicyWarning note={policies.groupPolicy} />
      <Fields draft={draft} onChange={setDraft} />
      {"problem" in read && <Alert tone="warn">{read.problem}</Alert>}
      {after && changed && <Changes before={before} after={after} />}
    </ActionDialog>
  );
}

/** Create a fine-grained policy, or change one. */
export function PolicyDialog({ deviceId, policy, onClose }: { deviceId: string; policy: FinePolicy | null; onClose: (c: boolean) => void }) {
  const run = useWinmod(deviceId);
  const [name, setName] = useState(policy?.name ?? "");
  const [precedence, setPrecedence] = useState(String(policy?.precedence ?? 10));
  const [draft, setDraft] = useState(() => toDraft(policy ?? NEW_POLICY));
  const read = fromDraft(draft);
  const order = /^\d+$/.test(precedence) && Number(precedence) >= 1 && Number(precedence) <= 2147483647;
  return (
    <ActionDialog
      open
      title={policy ? `Change ${policy.name}` : "Create a password policy"}
      description="A policy for certain users and groups. It counts instead of the domain's policy for them."
      verb={policy ? "Save" : "Create policy"}
      ready={"settings" in read && order && name.trim() !== ""}
      submit={() => {
        if (!("settings" in read)) throw new Error(read.problem);
        const params = { ...read.settings, precedence: Number(precedence) };
        return policy
          ? run("lockout_policy_set", { id: policy.id, ...params }, confirmFor("lockout_policy_set", policy.id))
          : run("lockout_policy_create", { name: name.trim(), ...params }, confirmFor("lockout_policy_create", name.trim()));
      }}
      done={() => <Done>{policy ? "The policy was changed." : "The policy was created. Add who it applies to."}</Done>}
      onClose={onClose}
    >
      {!policy && <TextField label="Name" value={name} onChange={(e) => setName(e.target.value)} maxLength={64} autoComplete="off" />}
      <TextField label="Precedence" type="number" min={1} hint="When two apply to someone, the lower number wins." value={precedence} onChange={(e) => setPrecedence(e.target.value)} />
      <Fields draft={draft} onChange={setDraft} />
      {"problem" in read && <Alert tone="warn">{read.problem}</Alert>}
    </ActionDialog>
  );
}

export function DeletePolicyDialog({ deviceId, policy, onClose }: { deviceId: string; policy: FinePolicy; onClose: (c: boolean) => void }) {
  const run = useWinmod(deviceId);
  return (
    <ActionDialog
      open
      title={`Delete ${policy.name}`}
      verb="Delete policy"
      danger
      confirmWord={policy.name}
      submit={() => run("lockout_policy_delete", { id: policy.id }, confirmFor("lockout_policy_delete", policy.id))}
      done={() => <Done>The policy was deleted.</Done>}
      onClose={onClose}
    >
      <Alert tone="warn">Everyone it applies to gets the next policy that fits them, or the domain&apos;s policy.</Alert>
    </ActionDialog>
  );
}

interface Found {
  id: string;
  sam: string;
  name: string;
  service: boolean;
}

/** Apply a policy to a user or a global security group, found by name. */
export function ApplyPolicyDialog({ deviceId, policy, onClose }: { deviceId: string; policy: FinePolicy; onClose: (c: boolean) => void }) {
  const run = useWinmod(deviceId);
  const [kind, setKind] = useState<"group" | "user">("group");
  const [q, setQ] = useState("");
  const [found, setFound] = useState<Found[] | null>(null);
  const [pick, setPick] = useState<Found | null>(null);
  const [service, setService] = useState("");
  const [problem, setProblem] = useState<string | null>(null);
  useEffect(() => {
    setFound(null);
    setPick(null);
  }, [kind]);
  useEffect(() => setService(""), [pick]);
  const search = async () => {
    setProblem(null);
    setPick(null);
    const params = { scope: "subtree", match: q.trim(), pageSize: 20 };
    try {
      const r = await run<UserPage | GroupPage>(kind === "user" ? "user_list" : "group_list", params);
      if (!r.ok || !r.data) {
        setProblem(r.failure?.message ?? "The controller did not answer.");
        return;
      }
      setFound(
        r.data.items
          .filter((i) => i.protection !== "protected" && (!("scope" in i) || (i.scope === "global" && i.category === "security")))
          .map((i) => ({ id: i.id, sam: i.sam, name: i.name, service: i.protection === "service" })),
      );
    } catch (e) {
      setProblem(e instanceof Error ? e.message : "The search did not run.");
    }
  };
  const confirmation = pick ? `service-account:${pick.sam}` : "";
  return (
    <ActionDialog
      open
      title={`Apply ${policy.name} to a user or group`}
      description="Only users and global security groups can have a password policy."
      verb="Apply"
      ready={pick !== null && (!pick.service || service === confirmation)}
      submit={() =>
        run("lockout_policy_apply", { id: policy.id, member: pick!.id, ...(pick!.service ? { serviceConfirm: service } : {}) }, confirmFor("lockout_policy_apply", policy.id))
      }
      done={() => <Done>The policy now applies to them.</Done>}
      onClose={onClose}
    >
      <Segmented label="What" value={kind} onChange={setKind} options={[{ value: "group", label: "Group" }, { value: "user", label: "User" }]} />
      <form
        className="flex gap-2"
        onSubmit={(e) => {
          e.preventDefault();
          void search();
        }}
      >
        <Input aria-label="Find by name" placeholder="Name or sign-in name starts with…" value={q} onChange={(e) => setQ(e.target.value)} maxLength={64} />
        <Button type="submit" size="sm">
          Find
        </Button>
      </form>
      {problem && <Alert tone="warn">{problem}</Alert>}
      {found && found.length === 0 && <p className="text-sm text-muted">Nothing that can have a policy matches.</p>}
      <ul className="flex flex-col gap-1 text-sm">
        {found?.map((f) => (
          <li key={f.id}>
            <label className="flex items-center gap-2">
              <input type="radio" name="subject" checked={pick?.id === f.id} onChange={() => setPick(f)} /> {f.name} <span className="text-xs text-muted">({f.sam})</span>
            </label>
          </li>
        ))}
      </ul>
      {pick?.service && <TextField label={`Type ${confirmation} to confirm it is a service account`} value={service} onChange={(e) => setService(e.target.value)} autoComplete="off" />}
    </ActionDialog>
  );
}

export function UnapplyPolicyDialog({ deviceId, policy, subject, onClose }: { deviceId: string; policy: FinePolicy; subject: PolicySubject; onClose: (c: boolean) => void }) {
  const run = useWinmod(deviceId);
  const [service, setService] = useState("");
  return (
    <ActionDialog
      open
      title={`Stop applying ${policy.name} to ${subject.name}`}
      description="They get the next policy that fits them, or the domain's policy."
      verb="Stop applying"
      danger
      submit={() =>
        run("lockout_policy_unapply", { id: policy.id, member: subject.id, ...(service ? { serviceConfirm: service } : {}) }, confirmFor("lockout_policy_unapply", policy.id))
      }
      done={() => <Done>The policy no longer applies to them.</Done>}
      onClose={onClose}
    >
      {subject.protection === "service" && (
        <>
          <Alert tone="warn" title="This looks like a service account">
            {subject.reason}. Changing its policy can stop the services that run as it.
          </Alert>
          <TextField label="Type service-account: and its sign-in name to confirm" value={service} onChange={(e) => setService(e.target.value)} autoComplete="off" />
        </>
      )}
    </ActionDialog>
  );
}
