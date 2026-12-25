// vyos-sources is the narrow adapter for the static exporter. The host
// receives only one operation ID. No argv, paths or shell code cross the
// socket. Always run the host end as the existing unprivileged exporter user.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"time"
)

const (
	sourceDir   = "/config/vyos-exporter/container-input"
	socketName  = "/vyos-sources.sock"
	maxResponse = 16 << 20
)

// IDs are append-only. Match v0.1.2's enabled operations and the pre-existing
// host sudoers grants. The first seven commands run without sudo.
var operations = []string{
	"/usr/sbin/ip -d -s -j link show",
	"/usr/sbin/ip -j addr show",
	"/usr/sbin/ip -j -4 route show table main",
	"/usr/sbin/ip -j -6 route show table main",
	"/usr/sbin/ip -j neigh show",
	"/usr/libexec/vyos/op_mode/route.py show_summary --family inet --raw",
	"/usr/libexec/vyos/op_mode/route.py show_summary --family inet6 --raw",
	"/usr/bin/sudo -n /usr/libexec/vyos-exporter/kea-helper statistics",
	"/usr/bin/sudo -n /usr/sbin/nft --json list table ip vyos_filter",
	"/usr/bin/sudo -n /usr/sbin/nft --json list table ip6 vyos_filter",
	"/usr/bin/sudo -n /usr/libexec/vyos/op_mode/nat.py show_statistics --direction source --family inet --raw",
	"/usr/bin/sudo -n /usr/libexec/vyos/op_mode/nat.py show_statistics --direction destination --family inet --raw",
	"/usr/bin/sudo -n /usr/libexec/vyos/op_mode/conntrack.py show_statistics --raw",
	"/usr/bin/sudo -n /usr/libexec/vyos/op_mode/ntp.py show_tracking --raw",
	"/usr/bin/sudo -n /usr/libexec/vyos/op_mode/ntp.py show_sources --raw",
	"/usr/bin/sudo -n /usr/libexec/vyos/op_mode/dhcp.py show_server_leases --family inet --raw",
	"/usr/bin/sudo -n /usr/libexec/vyos/op_mode/dhcp.py show_server_pool_statistics --family inet --raw",
	"/usr/bin/sudo -n /usr/libexec/vyos/op_mode/dhcp.py show_server_static_mappings --family inet --raw",
	"/usr/bin/sudo -n /usr/libexec/vyos/op_mode/dns.py show_forwarding_statistics --raw",
}

func operation(args []string) (byte, bool) {
	for id, op := range operations {
		if slices.Equal(strings.Fields(op), args) {
			return byte(id), true
		}
	}
	return 0, false
}

func request(socket string, args []string, out io.Writer) error {
	id, ok := operation(args)
	if !ok {
		return errors.New("unsupported operation")
	}
	c, err := net.DialTimeout("unix", socket, time.Second)
	if err != nil {
		return err
	}
	defer c.Close()
	c.SetDeadline(time.Now().Add(12 * time.Second))
	if _, err = c.Write([]byte{id}); err != nil {
		return err
	}
	var size uint32
	if binary.Read(c, binary.BigEndian, &size) != nil || size > maxResponse {
		return errors.New("host read failed")
	}
	_, err = io.CopyN(out, c, int64(size))
	return err
}

func respond(conn net.Conn, execute func([]string) ([]byte, error)) {
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(12 * time.Second))
	var id [1]byte
	if _, err := io.ReadFull(conn, id[:]); err != nil || int(id[0]) >= len(operations) {
		return
	}
	data, err := execute(strings.Fields(operations[id[0]]))
	if err != nil || len(data) > maxResponse {
		return
	}
	if binary.Write(conn, binary.BigEndian, uint32(len(data))) == nil {
		conn.Write(data)
	}
}

func run(argv []string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, argv[0], argv[1:]...)
	cmd.Env = []string{"PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C"}
	pipe, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	data, err := io.ReadAll(io.LimitReader(pipe, maxResponse+1))
	pipe.Close()
	wait := cmd.Wait()
	if err != nil {
		return nil, err
	}
	return data, wait
}

// The exporter tracks config revisions by hashing /config/config.boot. Give
// it a digest, never router credentials. Refresh without rewriting flash on
// every scrape. Its revision label will change once at migration.
func revision(input, output string) error {
	f, err := os.Open(input)
	if err != nil {
		return err
	}
	defer f.Close()
	h := sha256.New()
	if _, err = io.Copy(h, f); err != nil {
		return err
	}
	digest := []byte(hex.EncodeToString(h.Sum(nil)))
	if old, err := os.ReadFile(output); err == nil && bytes.Equal(old, digest) {
		return nil
	}
	tmp, err := os.CreateTemp(filepath.Dir(output), ".revision-")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	if _, err = tmp.Write(digest); err != nil {
		tmp.Close()
		return err
	}
	if err = tmp.Close(); err != nil {
		return err
	}
	if err = os.Chmod(tmp.Name(), 0640); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), output)
}

func serve() error {
	if os.Getuid() == 0 {
		return errors.New("refusing root")
	}
	const socket = sourceDir + socketName
	refresh := func() error { return revision("/config/config.boot", sourceDir+"/config.boot") }
	if err := refresh(); err != nil {
		return err
	}
	if f, err := os.Lstat(socket); err == nil && f.Mode()&os.ModeSocket != 0 {
		if err := os.Remove(socket); err != nil {
			return err
		}
	}
	listener, err := net.Listen("unix", socket)
	if err != nil {
		return err
	}
	defer listener.Close()
	if err = os.Chmod(socket, 0660); err != nil {
		return err
	}
	go func() {
		for range time.Tick(30 * time.Second) {
			if refresh() != nil {
				listener.Close()
				return
			}
		}
	}()
	slots := make(chan struct{}, 4)
	for {
		conn, err := listener.Accept()
		if err != nil {
			return err
		}
		select {
		case slots <- struct{}{}:
			go func() { defer func() { <-slots }(); respond(conn, run) }()
		default:
			conn.Close()
		}
	}
}

func ready() error {
	client := http.Client{Timeout: 2 * time.Second}
	res, err := client.Get("http://127.0.0.1:9612/readyz")
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK {
		return errors.New("exporter not ready")
	}
	return request("/config"+socketName, strings.Fields(operations[1]), io.Discard)
}

func main() {
	var err error
	switch {
	case len(os.Args) == 2 && filepath.Base(os.Args[0]) == "vyos-sources" && os.Args[1] == "serve":
		err = serve()
	// Podman executes the VyOS health check as "/bin/sh -c ready".
	// Deliberately accept just this exact invocation in the scratch image.
	case slices.Equal(os.Args, []string{"/bin/sh", "-c", "ready"}):
		err = ready()
	default:
		err = request("/config"+socketName, os.Args, os.Stdout)
	}
	if err != nil {
		os.Exit(1)
	}
}
