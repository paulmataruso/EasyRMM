//go:build !windows

package hvrelay

import (
	"context"
	"errors"
)

// NewWindowsAccounts returns an account maker that refuses everything: only Windows hosts run Hyper-V.
func NewWindowsAccounts() Accounts { return otherAccounts{} }

type otherAccounts struct{}

func (otherAccounts) Create(context.Context, CreateRequest) *Refusal {
	return refuse("account_refused")
}

func (otherAccounts) Remove(context.Context, string, string) error {
	return errors.New("this computer is not a Windows Hyper-V host")
}

func (otherAccounts) Sweep(context.Context, bool, []string) ([]string, error) { return nil, nil }
