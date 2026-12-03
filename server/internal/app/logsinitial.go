package app

import (
	"context"
	"fmt"
	"log/slog"

	"github.com/paulmataruso/easyrmm/server/internal/agentsettings"
	"github.com/paulmataruso/easyrmm/server/internal/config"
)

// applyLogsInitial sets the platform's log switches from EASYRMM_LOGS_INITIAL,
// once, when they were never set (ADR-0060). An upgrade has no value, so
// nothing is configured or collected until a super administrator turns the
// switches on in Settings.
func applyLogsInitial(ctx context.Context, cfg *config.Config, s *agentsettings.Service, log *slog.Logger) error {
	v, set, err := agentsettings.ParseLogsInitial(cfg.LogsInitial)
	if err != nil {
		return err
	}
	if !set {
		return nil
	}
	wrote, err := s.ApplyLogsInitial(ctx, v)
	if err != nil {
		return fmt.Errorf("setting the log switches from EASYRMM_LOGS_INITIAL: %w", err)
	}
	if wrote {
		log.Info("log switches set from the installation", "collect", v.Collect, "configure", v.Configure)
	}
	return nil
}
