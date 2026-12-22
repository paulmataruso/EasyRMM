//go:build windows

package inventory

import (
	"context"
	"errors"
	"runtime"
	"time"

	ole "github.com/go-ole/go-ole"
	"github.com/go-ole/go-ole/oleutil"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// warrantyWait bounds the WMI reads; a provider that hangs costs the
// inventory this long and no more.
const warrantyWait = 20 * time.Second

func warranty(ctx context.Context, sys agentproto.SystemInfo) *agentproto.WarrantyFact {
	done := make(chan *agentproto.WarrantyFact, 1)
	go func() { done <- readWarranty(sys, queryWMI) }()
	select {
	case f := <-done:
		return f
	case <-ctx.Done():
	case <-time.After(warrantyWait):
	}
	return nil
}

// queryWMI is wmiQuery through COM.
func queryWMI(namespace, wql string, props []string) ([]map[string]string, error) {
	runtime.LockOSThread()
	defer runtime.UnlockOSThread()
	const sFalse = 1 // already initialized on this thread
	if err := ole.CoInitializeEx(0, ole.COINIT_MULTITHREADED); err != nil {
		var oe *ole.OleError
		if !errors.As(err, &oe) || oe.Code() != sFalse {
			return nil, err
		}
	}
	defer ole.CoUninitialize()
	unknown, err := oleutil.CreateObject("WbemScripting.SWbemLocator")
	if err != nil {
		return nil, err
	}
	defer unknown.Release()
	locator, err := unknown.QueryInterface(ole.IID_IDispatch)
	if err != nil {
		return nil, err
	}
	defer locator.Release()
	conn, err := oleutil.CallMethod(locator, "ConnectServer", "", namespace)
	if err != nil {
		return nil, err
	}
	defer func() { _ = conn.Clear() }()
	set, err := oleutil.CallMethod(conn.ToIDispatch(), "ExecQuery", wql)
	if err != nil {
		return nil, err
	}
	defer func() { _ = set.Clear() }()
	var out []map[string]string
	err = oleutil.ForEach(set.ToIDispatch(), func(item *ole.VARIANT) error {
		d := item.ToIDispatch()
		defer d.Release()
		row := map[string]string{}
		for _, p := range props {
			v, err := oleutil.GetProperty(d, p)
			if err != nil {
				return err
			}
			if v.VT == ole.VT_BSTR {
				row[p] = v.ToString()
			}
			_ = v.Clear()
		}
		out = append(out, row)
		return nil
	})
	return out, err
}
