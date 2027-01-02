import { useEffect } from "react";
import { useNavigate, useParams, useSearchParams } from "react-router";
import { inSessionWindow } from "../devices/sessionWindow";
import { DirectViewer } from "./DirectViewer";

/**
 * The Quick Assist Direct viewer as a standalone, full-window page (ADR-0145 B1). The technician opens it from the Quick
 * Assist page in a window or tab of its own; the session id comes from the path and the computer's name from the query,
 * so the window needs no extra fetch. Ending the session closes its own window, or returns to Quick Assist when it is a
 * tab or was opened in place after a blocked pop-up.
 */
export function DirectScreenPage() {
  const { id = "" } = useParams();
  const [params] = useSearchParams();
  const name = params.get("name") ?? "";
  const navigate = useNavigate();

  useEffect(() => {
    const previous = document.title;
    document.title = `${name || "Screen"} · EasyRMM`;
    return () => {
      document.title = previous;
    };
  }, [name]);

  return (
    <DirectViewer
      session={{ id, deviceName: name }}
      onClose={() => {
        if (inSessionWindow()) window.close();
        else navigate("/quickassist");
      }}
    />
  );
}
