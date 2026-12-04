# Moving EasyRMM to a new name

Use this when the console gets a new name (a new domain, a rebrand) or moves from an IP address to a name. Everything is done in the console, under **Settings, Names**. The design is [ADR-0061](../architecture/adr/0061-moving-to-a-new-name.md).

Only a super administrator can move, and each step asks you to confirm it is you. The old name keeps working until you remove it, so you can **Move back** until then.

## Before you start

* Add the new name first, under **Settings, Certificates** (**Add a name**). The server orders a Let's Encrypt certificate for it and the remote access name, and reaches itself through them. This works on an installation with an IP address and on one with a name. Agents enrolled on an address reach a name through the computer's own trusted roots as well as the server's authority, so they can follow the move.
* Give the remote access name too (for example `mesh.rmm.example.com`) if you use remote access. It must be on the same site as the console name and contain a dot.

## Step 1: agents

Choose the new console address and, if you use remote access, its remote access address. Press **Move to**.

Step 1 waits for computers seen in the last 30 days whose agent cannot follow a move yet (an old build). The page lists them. **Update these agents** asks every outdated agent to update itself, and **Start anyway** starts the move over the list: those computers stay on the old name until they update or you move them by hand.

Each computer is told at its next check-in. Its EasyRMM agent first asks the new address to prove it is this server (a signature with a key the agent already trusts). Only then does it switch. If the proof fails, the agent stays where it is and the computer is listed under **Computers that could not move**, with the reason.

The EasyPatch agent on the computer moves the same way, with its own `set-server` command. It checks in at the new address first and changes nothing if the patching engine there does not accept it. An EasyPatch agent that is too old to have the command stays on the old name until it updates.

An agent that cannot reach its server for an hour tries the address it came from and goes back to it if that address proves itself, so a computer is never left without a server.

On a computer, `easyrmm-agent set-server https://rmm.example.com` (and `EasyPatch.Agent.exe set-server` or `easypatch-agent set-server`) does the same by hand.

### The `.env` file

A move does not change `.env`: the server cannot write the host's files. Once the move has started, the page shows the two lines to put in `.env` (`EASYRMM_PUBLIC_URL` and `EASYRMM_MESH_PUBLIC_URL`) so that an upgrade by `setup.sh` keeps the new name. Until you change them, nothing breaks.

If `.env` names a pair that no move explains (you edited it, or restored an older one), nothing moves by itself. The page offers **Move to the names in .env**, which is an ordinary step 1 with the same checks. The page also lists the servers that share the database and the names their `.env` gives, and **Forget** removes the record of one that has not been seen for 30 days. `setup.sh --upgrade` warns when `.env` differs from the running server.

The move is refused, with the list, while a computer's agent would not trust the new name: one on an IP address that needs an update first, one whose answer for the name failed or has not come, or one that has not said what it trusts. Update those agents, or press **Start anyway** to move without them.

## Step 2: remote access

When most computers have moved, press **Move remote access**. MeshCentral restarts under the new remote access name. This ends every open remote session, and the page says so before you confirm.

Each computer's remote agent follows its EasyRMM agent at its next check-in, within a minute or two for computers that are on. A computer that is off follows when it comes back. A computer whose EasyRMM agent has not moved loses remote access until it does, which is why the page shows how many have moved and who could not.

MeshCentral also makes a new code-signing certificate for the new name and signs the Windows remote agent with it again; the page says so before you confirm. The certificate that agents pin to know the server does not change, so no agent loses trust. What the new signature does on a Windows computer (for example with reputation tools) was not tested on one.

Remote access moves at most once in ten minutes: **Move back** after step 2 waits ten minutes, and so does step 2 after a move back.

## Step 3: single sign-on

Each single sign-on provider accepts a return to a redirect URI only after you registered it. Under **Settings, Single sign-on, Redirect URIs by name**, each name has its exact redirect URI. Register the new name's at the provider, then press **Test at the new name**: it signs you in there. A sign-in that completes at a name marks it as working. Until then people who start at the new name are sent through the old one, so sign-in never breaks.

Providers set up before the move keep working at the name they were registered for.

Single sign-on through SAML follows the same rule as OpenID Connect. Each name has its own entity ID and assertion consumer URL, shown under **SAML by name** on the Single sign-on tab. Register them at the identity provider, then press **Test at** next to the name; a sign-in that works there confirms it. Step 4 waits for every enabled SAML provider as it does for OpenID Connect ones.

## Step 4: browsers

When the new name works for every provider, press **Redirect browsers**. The old console name then sends every browser to the same page on the new name. People sign in again there, because a sign-in belongs to one name. IP addresses are never redirected: they stay the way in when DNS fails.

If a provider has not completed a sign-in at the new name, the page lists it and offers **Redirect anyway**.

## Security keys and passkeys

A key is tied to the name it was made for. After a move, keys from the old name keep working at the new one: the old name tells browsers which names may use its keys. New keys are made at the new name. The second-factor step asks for a person's new keys first, and for the old ones if those are all they have. A key that came from the old name shows **From the old name** on the account page, and its owner should add one at the new name too. After a move the sign-in page has a button for each earlier name, **Use a passkey from rmm.example.net**, for a passkey that browsers do not offer under the new name, and a person whose keys are all from an old name sees a reminder at the top of the console to add one at the new name.

Step 4 waits for people whose only second factor is such a key that has not yet worked at the new name, and lists them. Not every browser can use the old name's keys at the new name (Chrome and Edge 128 and later, Safari 18 and later, Firefox 152 and later after a prompt). Those people use their authenticator app or a recovery code, or you reset their second factor.

From step 4 every key is accepted only at the new name. The old name keeps answering `/.well-known/webauthn` while any key was made for it.

## Step 5: remove the old name

When browsers are redirected and every computer has moved, press **Remove the old name**. The old name then answers every request with an error that says to use the new name and gives the command to move a computer by hand (`easyrmm-agent set-server`). **Move back** is gone: the move is finished.

The step waits for:

* the updater's rollback window, which it reads from the updater's status, and an hour after it closes. A rollback restores the database from before the move;
* every computer seen in the last 30 days: none may still have its EasyRMM agent, its EasyPatch agent or its remote access agent on an old name. The page lists them;
* computers waiting for approval: they keep asking on the address they began with, which serves enrollment until this step. Once the old domain lapses, whoever holds it could give an EasyPatch agent left on it jobs.

**Remove anyway** (it asks you to confirm it is you) takes the step over that list.

IP addresses are never removed: they stay served while IP access is on, so a computer that never moved keeps its EasyRMM agent. Commands you handed out earlier (install scripts, Group Policy, Intune, packages) name the old address and stop working at this step. Replace them before it; the step's card on the page says where to get new ones.

The old name's certificate is no longer renewed after this step, unless a security key is still registered under that name (the name's passkey document needs it). The name is still answered, so a browser that comes to it is told where the console went, until the certificate runs out.

If a computer reports that the new address's confirmation did not verify, every super administrator gets a notice: the new name reaches another party from that computer. The computer stays where it was, and the audit log shows `device.address_refuse`.

## Move back

**Move back** sends agents to the name they left and returns remote access to its old name. Nothing done at other services has to be undone.
