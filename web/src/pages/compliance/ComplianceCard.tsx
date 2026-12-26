import { Link } from "react-router";
import { Card, Spinner } from "../../components/ui";
import { formatRelative } from "../../lib/format";
import { useScopeCompliance, type Scope } from "../organizations/overview/data";
import { ScoreLine } from "./ScoreLine";

/**
 * The organization's and the site's result card (ADR-0078, section 7): counts of the computers' stored results, with a
 * link to the organization's tab. It reads stored results and never starts a job. Hidden where the module is off or the
 * viewer may not see it.
 */
export function ComplianceCard({ scope }: { scope: Scope }) {
  const { on, summary: s } = useScopeCompliance(scope);
  const { organizationId } = scope;
  if (!on) return null;
  return (
    <Card title="Compliance" actions={<Link to={`/organizations/${organizationId}?tab=compliance`} className="text-sm text-accent underline">Details</Link>}>
      {!s ? (
        <Spinner />
      ) : s.devices === 0 ? (
        <p className="text-sm text-muted">No scan has read the computers here yet.</p>
      ) : (
        <>
          <dl className="grid grid-cols-3 gap-3 text-sm">
            <div>
              <dt className="text-xs text-muted">Meet</dt>
              <dd className="text-lg font-semibold tabular-nums">{s.meets}</dd>
            </div>
            <div>
              <dt className="text-xs text-muted">Do not meet</dt>
              <dd className="text-lg font-semibold tabular-nums">{s.doesNotMeet}</dd>
            </div>
            <div>
              <dt className="text-xs text-muted">Cannot tell</dt>
              <dd className="text-lg font-semibold tabular-nums">{s.cannotTell + s.stale}</dd>
            </div>
          </dl>
          <div className="mt-3">
            <ScoreLine score={s.score} scope="the computers here" />
          </div>
          <p className="mt-2 text-xs text-muted">
            {s.failingDevices} of {s.devices} computers have a control that does not meet. Last scan {s.lastScan ? formatRelative(s.lastScan) : "none yet"}.
          </p>
        </>
      )}
    </Card>
  );
}
