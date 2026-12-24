import { useState, type FormEvent } from "react";
import { fieldError } from "../../../api/client";
import { Alert, Button, Card, Mono, TextField } from "../../../components/ui";
import { isCode, keyed, trmmMessage, type TrmmImport, type Visible } from "./api";
import { KeyField, useCall } from "./shared";

export interface Connected {
  import: TrmmImport;
  visible: Visible;
}

function addressProblem(address: string): string | null {
  try {
    return new URL(address).protocol === "https:" ? null : "The address must start with https://.";
  } catch {
    return "Enter a full address, such as https://api.example.com.";
  }
}

export function ConnectStep({ onConnected }: { onConnected: (result: Connected, key: string) => void }) {
  const [address, setAddress] = useState("");
  const [key, setKey] = useState("");
  const [problem, setProblem] = useState<string | null>(null);
  const call = useCall<Connected>();
  const untrusted = isCode(call.error, "trmm_certificate_untrusted");
  const fingerprint = untrusted ? fieldError(call.error, "certificateSha256") : null;

  async function connect(certificateSha256?: string) {
    const found = addressProblem(address.trim());
    setProblem(found);
    if (found) return;
    const result = await call.run(() => keyed<Connected>("POST", "/connect", key.trim(), { address: address.trim(), ...(certificateSha256 && { certificateSha256 }) }));
    if (result) onConnected(result, key.trim());
  }
  const submit = (e: FormEvent) => {
    e.preventDefault();
    void connect();
  };
  const general = Boolean(call.error) && !untrusted && !fieldError(call.error, "address") && !fieldError(call.error, "key");

  return (
    <Card title="Connect to TacticalRMM">
      <form onSubmit={submit} noValidate className="max-w-xl space-y-3">
        <p className="text-sm text-muted">
          Use a read-only API key for this step, made in TacticalRMM under Settings, Global Settings, API Keys, for a user limited to the clients and sites you will
          import.
        </p>
        <TextField
          label="Address of TacticalRMM's API"
          type="url"
          placeholder="https://api.example.com"
          value={address}
          onChange={(e) => {
            setAddress(e.target.value);
            setProblem(null);
            call.reset();
          }}
          error={problem ?? fieldError(call.error, "address")}
          required
          autoFocus
        />
        <KeyField value={key} onChange={setKey} />
        {fieldError(call.error, "key") && <Alert tone="danger">{trmmMessage(call.error)}</Alert>}
        {general && <Alert tone="danger">{trmmMessage(call.error)}</Alert>}
        {untrusted && (
          <Alert tone="warn" title="This certificate is not trusted">
            <p>{trmmMessage(call.error)}</p>
            {fingerprint && (
              <>
                <p className="mt-2">
                  SHA-256: <Mono>{fingerprint}</Mono>
                </p>
                <Button className="mt-2" onClick={() => void connect(fingerprint)} loading={call.pending}>
                  Trust this certificate
                </Button>
              </>
            )}
          </Alert>
        )}
        <Button type="submit" variant="primary" loading={call.pending} disabled={!address.trim() || !key.trim()}>
          Connect
        </Button>
      </form>
    </Card>
  );
}
