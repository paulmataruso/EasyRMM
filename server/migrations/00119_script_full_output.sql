-- The full output of a script run (ADR-0064, "Full output"): a stream may now
-- hold up to 3 MiB and 1 KiB for the marker where output was cut, instead
-- of 257 KiB. The text is stored in the same columns, which PostgreSQL
-- compresses by itself (TOAST) beyond 2 KiB, and goes with the run when
-- retention removes it. No new table, so no new row-level security or grant.

-- +goose Up
ALTER TABLE job_runs DROP CONSTRAINT job_runs_stdout_check;
ALTER TABLE job_runs DROP CONSTRAINT job_runs_stderr_check;
ALTER TABLE job_runs
    ADD CONSTRAINT job_runs_stdout_check CHECK (octet_length(stdout) <= 3146752),
    ADD CONSTRAINT job_runs_stderr_check CHECK (octet_length(stderr) <= 3146752);

-- +goose Down
-- Output longer than the old limit is cut to its first 64 Ki characters
-- (at most 256 KiB), the most that always fits.
UPDATE job_runs SET stdout = left(stdout, 65536) WHERE octet_length(stdout) > 263168;
UPDATE job_runs SET stderr = left(stderr, 65536) WHERE octet_length(stderr) > 263168;
ALTER TABLE job_runs DROP CONSTRAINT job_runs_stdout_check;
ALTER TABLE job_runs DROP CONSTRAINT job_runs_stderr_check;
ALTER TABLE job_runs
    ADD CONSTRAINT job_runs_stdout_check CHECK (octet_length(stdout) <= 263168),
    ADD CONSTRAINT job_runs_stderr_check CHECK (octet_length(stderr) <= 263168);
