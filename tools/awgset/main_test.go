package main

import (
	"bytes"
	"encoding/base64"
	"errors"
	"strings"
	"testing"
	"time"
)

// made-up keys for the tests only
var (
	k1 = base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{1}, 32))
	k2 = base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{2}, 32))
	k3 = base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{3}, 32))
)

func fakeResolve(hp string) (string, error) {
	if strings.HasPrefix(hp, "vpn.example.net:") {
		return "203.0.113.7:" + strings.TrimPrefix(hp, "vpn.example.net:"), nil
	}
	return "", errors.New("no")
}

func conf() string {
	return bom + "[Interface]\r\nPrivateKey = " + k1 + "\r\nAddress = 10.8.1.2/32, fd00::2/128\r\nDNS = 1.1.1.1\r\nMTU = 1376\r\n" +
		"Jc = 4\nJmin = 40\nJmax = 70\nS1 = 15\nS2 = 18\nS3 = 20\nS4 = 23\n" +
		"H1 = 1000000-1999999\nH2 = 2000000-2999999\nH3 = 3000000-3999999\nH4 = 4000000-4999999\n" +
		"I1 = <b 0xc2000000><r 16><t>\n# a comment\n\n" +
		"[Peer]\nPublicKey = " + k2 + "\nPresharedKey = " + k3 + "\nEndpoint = vpn.example.net:51820\n" +
		"AllowedIPs = 0.0.0.0/0, ::/0\nPersistentKeepalive = 25\n"
}

func TestUapi(t *testing.T) {
	got, err := uapi(strings.NewReader(conf()), fakeResolve)
	if err != nil {
		t.Fatal(err)
	}
	want := "private_key=" + strings.Repeat("01", 32) + "\n" +
		"jc=4\njmin=40\njmax=70\ns1=15\ns2=18\ns3=20\ns4=23\n" +
		"h1=1000000-1999999\nh2=2000000-2999999\nh3=3000000-3999999\nh4=4000000-4999999\n" +
		"i1=<b 0xc2000000><r 16><t>\n" +
		"replace_peers=true\n" +
		"public_key=" + strings.Repeat("02", 32) + "\nreplace_allowed_ips=true\n" +
		"preshared_key=" + strings.Repeat("03", 32) + "\n" +
		"endpoint=203.0.113.7:51820\n" +
		"allowed_ip=0.0.0.0/0\nallowed_ip=::/0\npersistent_keepalive_interval=25\n"
	if got != want {
		t.Fatalf("got\n%s\nwant\n%s", got, want)
	}
}

func TestUapiErrorsHideValues(t *testing.T) {
	secret := "NotAKeyButSecret123"
	cases := map[string]string{
		"bad key":       "[Interface]\nPrivateKey = " + secret + "\n[Peer]\nPublicKey = " + k2 + "\n",
		"unknown key":   "[Interface]\nPrivateKey = " + k1 + "\nFoo = " + secret + "\n[Peer]\nPublicKey = " + k2 + "\n",
		"no peer":       "[Interface]\nPrivateKey = " + k1 + "\n",
		"no private":    "[Peer]\nPublicKey = " + k2 + "\n",
		"bad endpoint":  "[Interface]\nPrivateKey = " + k1 + "\n[Peer]\nPublicKey = " + k2 + "\nEndpoint = " + secret + ":1\n",
		"bad allowed":   "[Interface]\nPrivateKey = " + k1 + "\n[Peer]\nPublicKey = " + k2 + "\nAllowedIPs = " + secret + "\n",
		"outside":       "PrivateKey = " + k1 + "\n",
		"bad section":   "[Server]\n",
		"newline value": "[Interface]\nPrivateKey = " + k1 + "\nJc = 4\r5\n[Peer]\nPublicKey = " + k2 + "\n",
	}
	for name, c := range cases {
		_, err := uapi(strings.NewReader(c), fakeResolve)
		if err == nil {
			t.Errorf("%s: no error", name)
			continue
		}
		if strings.Contains(err.Error(), secret) || strings.Contains(err.Error(), k1) {
			t.Errorf("%s: the error shows the value: %v", name, err)
		}
	}
}

func TestAddr(t *testing.T) {
	a, m, err := addr(strings.NewReader(conf()))
	if err != nil || a != "10.8.1.2/32" || m != "1376" {
		t.Fatalf("got %q %q %v", a, m, err)
	}
	a, m, err = addr(strings.NewReader("[Interface]\nAddress = fd00::2/128, 10.0.0.5\n[Peer]\nAddress = 1.2.3.4/32\n"))
	if err != nil || a != "10.0.0.5/32" || m != "1280" {
		t.Fatalf("got %q %q %v", a, m, err)
	}
	if _, _, err = addr(strings.NewReader("[Interface]\nAddress = fd00::2/128\n")); err == nil {
		t.Fatal("no IPv4: no error")
	}
	if _, _, err = addr(strings.NewReader("[Interface]\nAddress = 10.0.0.5/32\nMTU = 99\n")); err == nil {
		t.Fatal("bad MTU: no error")
	}
}

func TestShowHidesKeys(t *testing.T) {
	ans := "private_key=" + strings.Repeat("01", 32) + "\nlisten_port=4000\npublic_key=" + strings.Repeat("02", 32) +
		"\nendpoint=203.0.113.7:51820\nlast_handshake_time_sec=990\nlast_handshake_time_nsec=0\nrx_bytes=1234\ntx_bytes=567\n" +
		"public_key=" + strings.Repeat("04", 32) + "\nlast_handshake_time_sec=0\nerrno=0\n"
	got := show(ans, time.Unix(1000, 0))
	want := "peer 1 handshake 10 rx 1234 tx 567\npeer 2 handshake -1 rx 0 tx 0\n"
	if got != want {
		t.Fatalf("got %q want %q", got, want)
	}
	if errnoOf(ans) != "0" || errnoOf("errno=22\n") != "22" {
		t.Fatal("errno")
	}
}
