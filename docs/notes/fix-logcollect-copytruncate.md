# fix/logcollect-copytruncate (rc.39 proof row 8)

Cause: every tailed application file already read through the audit reader's rotated-copy recovery, but the
recovery needs the file's start print, and the print was empty for a file under 256 bytes. A quiet server's
error.log (three short lines) is such a file, so no copy could be matched and the lines not yet read were lost.
Reproduced by TestCopytruncateOfAShortFileIsRecovered (failed before: 000 001 004).

Also: AppFilePaths listed only `<file>.1`; dateext (`error.log-20261212`) and `.0`/`.old` copies were never opened.

Fix: a file shorter than the print is printed over what it has ("s<len>.<hash>") and matched by hashing the same
number of leading bytes of the live file or the copy; the print check, 16 MiB cap and no-duplicates behaviour are
unchanged. AppFilePaths adds uncompressed `<file>.*` and `<file>-*` siblings. The loss warning now names the reader.
Proof on .78: real logrotate copytruncate, test log in a staging folder: E1-E3, F1-F5 (written before the rotation),
G1-G3 each arrived once. Staging removed.
