//go:build linux

package sshmgr

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"testing"

	"golang.org/x/crypto/ssh"

	"github.com/paulmataruso/easyrmm/internal/linuxrevert"
)

func TestSettingValidators(t *testing.T) {
	ok := []map[string][]string{
		{"AuthenticationMethods": {"publickey,password"}},
		{"AuthenticationMethods": {"publickey", "password"}},
		{"AuthenticationMethods": {"any"}},
		{"MaxStartups": {"10:30:100"}},
		{"MaxStartups": {"20"}},
		{"ListenAddress": {"10.0.0.5", "[::1]:2222"}},
		{"AllowUsers": {"alice", "bob@10.0.0.*"}},
		{"LogLevel": {"verbose"}},
		{"AllowUsers": {}}, // an empty list removes the key
	}
	for _, s := range ok {
		if _, err := Spec(s).normalise(); err != nil {
			t.Errorf("%v: %v", s, err)
		}
	}
	bad := []map[string][]string{
		{"AuthenticationMethods": {"telepathy"}},
		{"AuthenticationMethods": {"any", "password"}},
		{"MaxStartups": {"10:30"}},
		{"Port": {"22", "22"}},
		{"Port": {"022"}},
		{"ListenAddress": {"1.2.3.4:99999"}},
		{"LogLevel": {"DEBUG3"}},
		{"X11Forwarding": {"yes", "no"}},
	}
	for _, s := range bad {
		if _, err := Spec(s).normalise(); code(err) != "bad_value" {
			t.Errorf("%v: %v", s, err)
		}
	}
}

func TestArmFailCodesAndWindow(t *testing.T) {
	for in, want := range map[string]string{
		"revert_pending": "revert_pending", "container": "container", "bad_args": "internal", "revert_unavailable": "revert_unavailable",
	} {
		if got := code(armFail(linuxrevert.Result{Code: in, Detail: "x"})); got != want {
			t.Errorf("%s: %s", in, got)
		}
	}
	if w, err := windowOf(0); err != nil || w != defaultWindow {
		t.Error(w, err)
	}
	if w, _ := windowOf(300); w != 300 {
		t.Error(w)
	}
	for _, bad := range []int{1, 59, 299, 1801} {
		if _, err := windowOf(bad); code(err) != "bad_params" {
			t.Errorf("window %d", bad)
		}
	}
}

func TestProbeHost(t *testing.T) {
	for _, tc := range []struct {
		l    []string
		want string
	}{
		{nil, "127.0.0.1"}, {[]string{"0.0.0.0:22"}, "127.0.0.1"}, {[]string{"10.0.0.5:22"}, "10.0.0.5"},
		{[]string{"10.0.0.5:22", "0.0.0.0:22"}, "127.0.0.1"}, {[]string{"[::1]:22"}, "::1"},
	} {
		if got := probeHost(map[string][]string{"listenaddress": tc.l}); got != tc.want {
			t.Errorf("%v: %s", tc.l, got)
		}
	}
}

func ecdsaKey(t *testing.T, bits int) any {
	t.Helper()
	curve := map[int]elliptic.Curve{256: elliptic.P256(), 384: elliptic.P384(), 521: elliptic.P521()}[bits]
	k, err := ecdsa.GenerateKey(curve, rand.Reader)
	must(t, err)
	return k
}

func TestGenerateLikeEveryKeyType(t *testing.T) {
	rsaK, err := rsa.GenerateKey(rand.Reader, 2048)
	must(t, err)
	for _, k := range []any{mustEd25519(t), ecdsaKey(t, 256), ecdsaKey(t, 384), ecdsaKey(t, 521), rsaK} {
		b, err := marshalPrivate(k)
		must(t, err)
		s, err := ssh.ParsePrivateKey(b)
		must(t, err)
		priv, err := generateLike(s.PublicKey())
		must(t, err)
		b2, err := marshalPrivate(priv)
		must(t, err)
		s2, err := ssh.ParsePrivateKey(b2)
		must(t, err)
		if s2.PublicKey().Type() != s.PublicKey().Type() || ssh.FingerprintSHA256(s2.PublicKey()) == ssh.FingerprintSHA256(s.PublicKey()) {
			t.Errorf("%s: same type, new key expected", s.PublicKey().Type())
		}
		if s.PublicKey().Type() == ssh.KeyAlgoRSA && keyBits(s2.PublicKey()) != 3072 {
			t.Errorf("a 2048-bit RSA key is replaced by %d bits", keyBits(s2.PublicKey()))
		}
		if len(algsFor(s.PublicKey())) == 0 {
			t.Error("no algorithms")
		}
	}
}
