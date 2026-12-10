-- Session wallpaper (ADR-0111): while a technician has a remote desktop session open, the agent shows the device's
-- details on the desktop and puts the user's wallpaper back after. On by default; an organization can turn it off.
-- The integrator renumbers this file.

-- +goose Up
ALTER TABLE organizations ADD COLUMN session_wallpaper boolean NOT NULL DEFAULT true;

-- +goose Down
ALTER TABLE organizations DROP COLUMN session_wallpaper;
