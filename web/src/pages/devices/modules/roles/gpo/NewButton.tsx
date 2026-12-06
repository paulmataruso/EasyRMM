import { Plus } from "lucide-react";
import { Button } from "../../../../../components/ui";

/**
 * "New…": the one way every list of the editor adds something, wherever Group Policy Management allows adding. `what` names the thing
 * for a screen reader and the tooltip, since a list can have more than one (a rule collection, a script kind).
 */
export function NewButton({ what, onClick }: { what: string; onClick: () => void }) {
  return (
    <Button size="sm" icon={<Plus className="size-3.5" aria-hidden />} aria-label={`New ${what}`} title={`New ${what}`} onClick={onClick}>
      New…
    </Button>
  );
}
