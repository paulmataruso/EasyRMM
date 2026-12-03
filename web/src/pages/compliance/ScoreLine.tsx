import type { ComplianceScore } from "../../api/types";
import { Badge } from "../../components/ui";
import { postureBadge, POSTURE_PHRASES } from "../devices/postureText";

/**
 * The shared security score (ADR-0082) on a compliance screen: the same figure, in the same words and colours, as the
 * Devices page and a computer's security posture card. It is the weight of the controls in place over the weight of those
 * that apply, so a result that is unknown or too old counts as not in place. It says nothing the requirements do not.
 */
export function ScoreLine({ score, scope }: { score: ComplianceScore; scope: string }) {
  if (score.applicableWeight === 0) {
    return <p className="text-sm text-muted">No score yet for {scope}: no control that applies has a result.</p>;
  }
  const b = postureBadge({ word: score.word, percent: score.percent, failing: score.failing, cannotTell: score.cannotTell });
  return (
    <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
      <Badge tone={b.tone} title={b.title} className="tabular-nums">
        {b.label}
      </Badge>
      <span className="text-sm">{POSTURE_PHRASES[score.word]}</span>
      <span className="text-xs text-muted">
        {score.meeting.toLocaleString()} of {(score.meeting + score.failing + score.cannotTell).toLocaleString()} results in place for {scope}. Worked out as on the Devices page, with every control weighing the same.
      </span>
    </div>
  );
}
