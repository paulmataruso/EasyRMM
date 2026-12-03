package jobs

import (
	"context"
	"fmt"
)

// Notice kinds of the exported files' storage (ADR-0068, ADR-0053): one is
// open at a time, at the level the files have now.
const (
	NoticeFilesNearFull = "eventlog_files_near_full"
	NoticeFilesFull     = "eventlog_files_full"
	noticeFilesSubject  = "eventlog-files"
	// filesNoticeAt is the share of the limit, in percent, at which the
	// first notice opens.
	filesNoticeAt = 80
)

// PlatformNotices raises and resolves notices about the platform itself,
// which super administrators see (notify.Service).
type PlatformNotices interface {
	RaisePlatformNotice(ctx context.Context, kind, subject, title, detail string) error
	ResolvePlatformNotice(ctx context.Context, kind, subject string) error
}

// SetNotices sets where the storage notices go. Without it none is raised.
func (s *Service) SetNotices(n PlatformNotices) { s.notices = n }

// CheckFilesNotice opens a notice when the files kept and staged reach 80% of
// the limit, a second one at 100% (where new exports are refused), and
// resolves them when the files fall below 80% again.
func (s *Service) CheckFilesNotice(ctx context.Context) error {
	if s.notices == nil {
		return nil
	}
	used, limit, err := s.FilesUsage(ctx)
	if err != nil {
		return err
	}
	return s.applyFilesNotice(ctx, used, limit)
}

func (s *Service) applyFilesNotice(ctx context.Context, used, limit int64) error {
	var open, other, title string
	switch {
	case limit > 0 && used >= limit:
		open, other = NoticeFilesFull, NoticeFilesNearFull
		title = "The space for exported event log files is full"
	case limit > 0 && used*100 >= limit*filesNoticeAt:
		open, other = NoticeFilesNearFull, NoticeFilesFull
		title = "The space for exported event log files is nearly full"
	default:
		if err := s.notices.ResolvePlatformNotice(ctx, NoticeFilesNearFull, noticeFilesSubject); err != nil {
			return err
		}
		return s.notices.ResolvePlatformNotice(ctx, NoticeFilesFull, noticeFilesSubject)
	}
	if err := s.notices.ResolvePlatformNotice(ctx, other, noticeFilesSubject); err != nil {
		return err
	}
	const gib = float64(1 << 30)
	detail := fmt.Sprintf("The files kept take %.2f GiB of the %.2f GiB limit (%d%%). Exports and the backups of cleared logs are refused at the limit. They are kept 24 hours; raise the limit under Settings, General.",
		float64(used)/gib, float64(limit)/gib, used*100/limit)
	return s.notices.RaisePlatformNotice(ctx, open, noticeFilesSubject, title, detail)
}
