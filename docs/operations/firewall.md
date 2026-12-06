# Firewall rules in the console

Open a computer, then its Firewall tab. Every rule row has one menu: right-click it, or use the "..." button.

- **Edit** changes the rule in place. On Windows the rule is picked by its own Name, so two rules with one display name can be changed separately. On Linux the agent changes it only if it is still the rule that was listed; the console asks for a second factor and the computer name.
- **Duplicate** opens the form with the rule copied. **Enable/Disable** (Windows) and **Delete/Remove** are in the same menu.
- A rule the form cannot show (Group Policy, or text the form cannot read) says why in the menu and offers a copy only.
- **Add from the library** fills the form with a well-known service (HTTP, HTTPS, SSH, Remote Desktop and so on). Drop-downs list what the computer has: installed programs, services and adapters (Windows); zones, interfaces, services and ufw profiles (Linux).
- A change to a rule EasyRMM did not add waits to be kept; the banner at the top of the tab counts down and offers Keep or Revert.
