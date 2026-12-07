/**
 * What the refusal codes of the agent install say that the contract does not (ADR-0104): the contract's own codes (guest_no_route,
 * guest_auth_failed and the rest) are in access/refusals.ts. The words of already_installed in this dialog are in InstallDialog.tsx.
 */
export const INSTALL_REFUSALS: Record<string, string> = {
  install_failed: "The installer in the virtual machine stopped with an error. Use Clean up to remove what it left, then try again.",
};
