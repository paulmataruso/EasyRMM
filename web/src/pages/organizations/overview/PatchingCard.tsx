import { Link } from "react-router";
import { Badge, Card, KeyValueList, type Tone } from "../../../components/ui";
import { formatNumber } from "../../../lib/format";
import { scopeLink, useScopePatching, type Scope } from "./data";

const count = (n: number, tone: Tone) => <Badge tone={n > 0 ? tone : "neutral"}>{formatNumber(n)}</Badge>;

/** How the scope's computers stand in the patching engine; nothing where none reports to it. */
export function PatchingCard({ scope }: { scope: Scope }) {
  const p = useScopePatching(scope);
  if (!p) return null;
  return (
    <Card
      title="Patching"
      actions={
        <Link to={scopeLink("/patching", scope, { tab: "overview" })} className="text-xs text-accent hover:underline">
          Details
        </Link>
      }
    >
      <KeyValueList
        items={[
          ["Up to date", <Badge key="u" tone="ok">{formatNumber(p.upToDate)}</Badge>],
          ["Updates missing", count(p.missing, "warn")],
          ["Updates failed", count(p.failed, "danger")],
          ["Restart needed", count(p.restart, "warn")],
          ["Missing an exploited fix", count(p.exploited, "danger")],
          ...(p.notReporting > 0 ? ([["Not reporting", formatNumber(p.notReporting)]] as [string, string][]) : []),
        ]}
      />
    </Card>
  );
}
