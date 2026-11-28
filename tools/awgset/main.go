// awgset: sets up an amneziawg-go interface from an AWG config (the wg-quick form Zapret KVN and Amnezia give),
// without the C tool "awg": it speaks amneziawg-go's UAPI (a text protocol over the unix socket
// /var/run/amneziawg/IFACE.sock, the same as wireguard-go's). Why (28.11.2026): KeeneticOS 3.8.7 on KN-1710 has
// no AWG 2.0; amneziawg-go is built for mipsle, and "awg" would need a C cross-compiler; BusyBox nc has no unix
// sockets and socat is not installed. Built the same way as amneziawg-go:
//   GOOS=linux GOARCH=mipsle GOMIPS=softfloat CGO_ENABLED=0 go build -trimpath -ldflags "-s -w"
//
//   awgset set IFACE CONF    the keys, AWG 2.0 masking (Jc Jmin Jmax S1-S4 H1-H4 I1-I5) and the peers
//   awgset addr CONF         prints "ADDRESS MTU" (the first IPv4 Address; MTU 1280 when the config has none)
//   awgset show IFACE        numbers only: per peer the handshake age (s, -1: none yet), received, sent bytes
//
// Secrets: the keys are read from CONF and written only to the socket; nothing here prints a key, an endpoint
// or the config. An error names the line number and key, never the value.
package main

import (
	"bufio"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"strconv"
	"strings"
	"time"
)

var sockDir = "/var/run/amneziawg"

const bom = "\xef\xbb\xbf" // a config saved by Windows Notepad starts with it

// the [Interface] keys passed to amneziawg-go as they are (lower case): AWG 1.0/1.5/2.0 masking
var ifaceKeys = map[string]bool{
	"jc": true, "jmin": true, "jmax": true, "s1": true, "s2": true, "s3": true, "s4": true,
	"h1": true, "h2": true, "h3": true, "h4": true, "i1": true, "i2": true, "i3": true, "i4": true, "i5": true,
}

// ignored here: used by the shell (Address, MTU) or wg-quick only
var ignored = map[string]bool{"address": true, "mtu": true, "dns": true, "table": true, "saveconfig": true,
	"preup": true, "postup": true, "predown": true, "postdown": true}

type resolver func(hostport string) (string, error)

func keyHex(b64 string) (string, error) {
	k, err := base64.StdEncoding.DecodeString(b64)
	if err != nil || len(k) != 32 {
		return "", errors.New("not a 32-byte base64 key")
	}
	return hex.EncodeToString(k), nil
}

// uapi turns an AWG config into the body of a UAPI "set=1" request (without "set=1" and the blank line)
func uapi(conf io.Reader, resolve resolver) (string, error) {
	var dev, peers strings.Builder
	section, n, havePriv, npeers := "", 0, false, 0
	sc := bufio.NewScanner(conf)
	sc.Buffer(make([]byte, 64*1024), 1024*1024) // I1-I5 can be long
	for sc.Scan() {
		n++
		line := strings.TrimSpace(strings.TrimPrefix(sc.Text(), bom))
		if line == "" || line[0] == '#' || line[0] == ';' {
			continue
		}
		if line[0] == '[' {
			section = strings.ToLower(strings.Trim(line, "[] \t"))
			switch section {
			case "interface":
			case "peer":
				npeers++
			default:
				return "", fmt.Errorf("line %d: unknown section", n)
			}
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			return "", fmt.Errorf("line %d: no '='", n)
		}
		k, v = strings.ToLower(strings.TrimSpace(k)), strings.TrimSpace(v)
		bad := func(what string) error { return fmt.Errorf("line %d: %s: %s", n, k, what) }
		switch section {
		case "interface":
			switch {
			case k == "privatekey":
				h, err := keyHex(v)
				if err != nil {
					return "", bad(err.Error())
				}
				fmt.Fprintf(&dev, "private_key=%s\n", h)
				havePriv = true
			case k == "listenport":
				if _, err := strconv.ParseUint(v, 10, 16); err != nil {
					return "", bad("not a port")
				}
				fmt.Fprintf(&dev, "listen_port=%s\n", v)
			case k == "fwmark":
				fmt.Fprintf(&dev, "fwmark=%s\n", v)
			case ifaceKeys[k]:
				if strings.ContainsAny(v, "\n\r") {
					return "", bad("bad value")
				}
				fmt.Fprintf(&dev, "%s=%s\n", k, v)
			case ignored[k]:
			default:
				return "", bad("unknown key")
			}
		case "peer":
			switch k {
			case "publickey":
				h, err := keyHex(v)
				if err != nil {
					return "", bad(err.Error())
				}
				fmt.Fprintf(&peers, "public_key=%s\nreplace_allowed_ips=true\n", h)
			case "presharedkey":
				h, err := keyHex(v)
				if err != nil {
					return "", bad(err.Error())
				}
				fmt.Fprintf(&peers, "preshared_key=%s\n", h)
			case "endpoint":
				ep, err := resolve(v)
				if err != nil {
					return "", bad("cannot resolve")
				}
				fmt.Fprintf(&peers, "endpoint=%s\n", ep)
			case "allowedips":
				for _, p := range strings.Split(v, ",") {
					p = strings.TrimSpace(p)
					if p == "" {
						continue
					}
					if _, _, err := net.ParseCIDR(p); err != nil {
						return "", bad("not a network")
					}
					fmt.Fprintf(&peers, "allowed_ip=%s\n", p)
				}
			case "persistentkeepalive":
				if _, err := strconv.ParseUint(v, 10, 16); err != nil {
					return "", bad("not a number")
				}
				fmt.Fprintf(&peers, "persistent_keepalive_interval=%s\n", v)
			default:
				return "", bad("unknown key")
			}
		default:
			return "", fmt.Errorf("line %d: outside a section", n)
		}
	}
	if err := sc.Err(); err != nil {
		return "", err
	}
	if !havePriv {
		return "", errors.New("no PrivateKey in [Interface]")
	}
	if npeers == 0 {
		return "", errors.New("no [Peer]")
	}
	// the device lines first: amneziawg-go reads lines after the first public_key as the peer's
	return dev.String() + "replace_peers=true\n" + peers.String(), nil
}

// addr: the first IPv4 address of [Interface] and the MTU
func addr(conf io.Reader) (string, string, error) {
	section, a, mtu := "", "", "1280"
	sc := bufio.NewScanner(conf)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		line := strings.TrimSpace(strings.TrimPrefix(sc.Text(), bom))
		if strings.HasPrefix(line, "[") {
			section = strings.ToLower(strings.Trim(line, "[] \t"))
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok || section != "interface" {
			continue
		}
		switch strings.ToLower(strings.TrimSpace(k)) {
		case "address":
			for _, p := range strings.Split(v, ",") {
				p = strings.TrimSpace(p)
				if ip, _, err := net.ParseCIDR(p); err == nil && ip.To4() != nil && a == "" {
					a = p
				} else if ip := net.ParseIP(p); ip != nil && ip.To4() != nil && a == "" {
					a = p + "/32"
				}
			}
		case "mtu":
			m, err := strconv.Atoi(strings.TrimSpace(v))
			if err != nil || m < 576 || m > 9000 {
				return "", "", errors.New("bad MTU")
			}
			mtu = strconv.Itoa(m)
		}
	}
	if a == "" {
		return "", "", errors.New("no IPv4 Address in [Interface]")
	}
	return a, mtu, sc.Err()
}

func resolveUDP4(hostport string) (string, error) {
	a, err := net.ResolveUDPAddr("udp4", hostport)
	if err != nil {
		return "", err
	}
	return a.String(), nil
}

// talk sends one UAPI request and returns the answer up to the blank line
func talk(iface, req string) (string, error) {
	c, err := net.DialTimeout("unix", sockDir+"/"+iface+".sock", 5*time.Second)
	if err != nil {
		return "", errors.New("no amneziawg-go socket for " + iface)
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(10 * time.Second))
	if _, err := io.WriteString(c, req); err != nil {
		return "", err
	}
	var b strings.Builder
	sc := bufio.NewScanner(c)
	sc.Buffer(make([]byte, 64*1024), 1024*1024)
	for sc.Scan() {
		if sc.Text() == "" {
			break
		}
		b.WriteString(sc.Text() + "\n")
	}
	return b.String(), sc.Err()
}

func errnoOf(ans string) string {
	for _, l := range strings.Split(ans, "\n") {
		if strings.HasPrefix(l, "errno=") {
			return strings.TrimPrefix(l, "errno=")
		}
	}
	return "?"
}

// show: numbers only, from a "get=1" answer
func show(ans string, now time.Time) string {
	var out strings.Builder
	peer, hs, rx, tx := 0, int64(0), "0", "0"
	flush := func() {
		if peer == 0 {
			return
		}
		age := int64(-1)
		if hs > 0 {
			age = now.Unix() - hs
		}
		fmt.Fprintf(&out, "peer %d handshake %d rx %s tx %s\n", peer, age, rx, tx)
	}
	for _, l := range strings.Split(ans, "\n") {
		k, v, _ := strings.Cut(l, "=")
		switch k {
		case "public_key":
			flush()
			peer, hs, rx, tx = peer+1, 0, "0", "0"
		case "last_handshake_time_sec":
			hs, _ = strconv.ParseInt(v, 10, 64)
		case "rx_bytes":
			rx = v
		case "tx_bytes":
			tx = v
		}
	}
	flush()
	return out.String()
}

func die(f string, a ...any) {
	fmt.Fprintf(os.Stderr, "awgset: "+f+"\n", a...)
	os.Exit(1)
}

func main() {
	if len(os.Args) < 3 {
		die("usage: awgset set IFACE CONF | addr CONF | show IFACE")
	}
	switch os.Args[1] {
	case "set":
		if len(os.Args) != 4 {
			die("usage: awgset set IFACE CONF")
		}
		f, err := os.Open(os.Args[3])
		if err != nil {
			die("cannot read the config")
		}
		body, err := uapi(f, resolveUDP4)
		f.Close()
		if err != nil {
			die("config: %v", err)
		}
		ans, err := talk(os.Args[2], "set=1\n"+body+"\n")
		if err != nil {
			die("%v", err)
		}
		if e := errnoOf(ans); e != "0" {
			die("amneziawg-go refused the config (errno=%s)", e)
		}
	case "addr":
		f, err := os.Open(os.Args[2])
		if err != nil {
			die("cannot read the config")
		}
		a, m, err := addr(f)
		f.Close()
		if err != nil {
			die("config: %v", err)
		}
		fmt.Println(a, m)
	case "show":
		ans, err := talk(os.Args[2], "get=1\n\n")
		if err != nil {
			die("%v", err)
		}
		if e := errnoOf(ans); e != "0" {
			die("errno=%s", e)
		}
		fmt.Print(show(ans, time.Now()))
	default:
		die("unknown command")
	}
}
