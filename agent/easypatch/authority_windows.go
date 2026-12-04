package easypatch

import (
	"encoding/base64"
	"errors"
	"fmt"
	"strings"

	"golang.org/x/sys/windows/registry"
)

// The patching agent's settings on Windows: HKLM\SOFTWARE\EasyPatch\Agent,
// 64-bit view, which the MSI writes (SERVERURL, SERVERCACERT).
const (
	patchKey       = `SOFTWARE\EasyPatch\Agent`
	patchCAValue   = "ServerCaCertificate"
	patchURLValue  = "ServerUrl"
	registryAccess = registry.QUERY_VALUE | registry.SET_VALUE | registry.WOW64_64KEY
)

type registryBootstrap struct{}

func defaultBootstrapCA() BootstrapCA { return registryBootstrap{} }

func (registryBootstrap) Read() ([]byte, string, error) {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, patchKey, registryAccess)
	if errors.Is(err, registry.ErrNotExist) {
		return nil, "", nil
	}
	if err != nil {
		return nil, "", err
	}
	defer k.Close()
	url, _, _ := k.GetStringValue(patchURLValue)
	ca, _, err := k.GetStringValue(patchCAValue)
	if errors.Is(err, registry.ErrNotExist) || strings.TrimSpace(ca) == "" {
		return nil, strings.TrimSpace(url), nil
	}
	if err != nil {
		return nil, "", err
	}
	der, err := base64.StdEncoding.DecodeString(strings.TrimSpace(ca))
	if err != nil {
		return nil, "", fmt.Errorf("%s is not base64", patchCAValue)
	}
	return der, strings.TrimSpace(url), nil
}

func (registryBootstrap) Write(der []byte) error {
	k, err := registry.OpenKey(registry.LOCAL_MACHINE, patchKey, registryAccess)
	if err != nil {
		return err
	}
	defer k.Close()
	return k.SetStringValue(patchCAValue, base64.StdEncoding.EncodeToString(der))
}
