# Managing SSH on a Linux computer

The device's **SSH** tab (Linux computers with the EasyRMM agent) manages sshd and keys. Reading needs `device.view`;
changing needs `device.harden`. See ADR-0102.

## Sections

* **Overview**: sshd's version, service and ports, crypto policy, SELinux, and who is signed in over SSH now. Restart
  asks you to type the computer's name.
* **Settings**: every setting with the file it comes from. Settings that hardening sets are marked and not changed here.
  Ciphers, key exchange, MACs, host key lines and subsystems are read only.
* **Authorized keys**: each account's keys. Add a key (pasted, or from the organization's key library) or remove one;
  both ask you to type the account name.
* **Host keys**: the keys sshd presents, their backups in the keystore, a new key, and putting a backup back.
* **Key pairs**: the private keys in accounts' `.ssh` folders; make a pair, back it up, put one back.

Every row has one right-click menu (or the Actions button, or Shift+F10).

## Changing sshd settings

1. **Change settings**, pick the new values, **Preview**. The computer checks the result with a real `sshd -t` on a
   private copy and shows the difference, the effective values and the guards.
2. If a guard refuses (no administrator could sign in, an open session would be cut, the firewall does not allow the
   new port), the change cannot be applied.
3. Type the computer's name and **Apply and arm the revert**. The computer arms the revert before it writes anything.
4. The banner at the top counts down. Test your sign-in from where you usually connect, then **Keep the change**. If
   you do nothing, or the computer cannot be reached, it goes back by itself. The time to test is 5 to 30 minutes (10 by default).

New host keys and putting a host key back go through the same banner.

## The keystore

Backing up a key needs the keystore to be set up and the organization's key to exist (a sealed keystore is fine).
Putting a key back, or showing a private key, needs the keystore open. The note at the top of the tab says what is
missing. Showing a private key asks for your second factor and a reason, and is recorded.
