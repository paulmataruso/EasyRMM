import { Star } from "lucide-react";
import { api, errorMessage } from "../../api/client";
import { useApiMutation } from "../../api/hooks";
import type { Script } from "../../api/types";
import { useToast } from "../../components/Toast";
import { cx } from "../../components/ui";

/**
 * The star that adds a script to the signed-in person's favourites, or takes it out. Favourites are personal: the
 * Run script item in the navigation tree lists them for a device.
 */
export function FavoriteStar({ script }: { script: Pick<Script, "id" | "name" | "favorite"> }) {
  const toast = useToast();
  const toggle = useApiMutation((favorite: boolean) => (favorite ? api.put(`/scripts/${script.id}/favorite`) : api.del(`/scripts/${script.id}/favorite`)), {
    invalidate: ["/scripts"],
  });
  const label = script.favorite ? `Remove ${script.name} from your favourites` : `Add ${script.name} to your favourites`;
  return (
    <button
      type="button"
      aria-label={label}
      aria-pressed={script.favorite}
      title={script.favorite ? "Remove from your favourites" : "Add to your favourites"}
      disabled={toggle.isPending}
      onClick={(e) => {
        e.stopPropagation();
        toggle.mutate(!script.favorite, { onError: (err) => toast.error(errorMessage(err)) });
      }}
      className={cx(
        "inline-flex size-8 items-center justify-center rounded-md hover:bg-hover disabled:opacity-60",
        script.favorite ? "text-warn" : "text-muted hover:text-fg",
      )}
    >
      <Star className={cx("size-4", script.favorite && "fill-current")} aria-hidden />
    </button>
  );
}
