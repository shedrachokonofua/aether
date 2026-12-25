package main

import (
	"bytes"
	"errors"
	"net"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestClosedOperationList(t *testing.T) {
	for id, item := range operations {
		argv := strings.Fields(item)
		got, ok := operation(argv)
		if !ok || int(got) != id {
			t.Fatalf("invalid or duplicate operation %d", id)
		}
		for _, bad := range [][]string{append(argv, "unexpected"), argv[:len(argv)-1], {argv[0], strings.Join(argv[1:], " ")}, {"/usr/bin/sudo", "-n", "/bin/sh"}} {
			if _, ok := operation(bad); ok {
				t.Fatalf("accepted malformed argv for operation %d", id)
			}
		}
	}
}

func TestReadOnlySocket(t *testing.T) {
	// Keep the path short on Darwin's 104-byte Unix sockets.
	dir, err := os.MkdirTemp("/tmp", "vyos-input-")
	if err != nil {
		t.Fatal(err)
	}
	defer os.RemoveAll(dir)
	socket := filepath.Join(dir, "s")
	l, err := net.Listen("unix", socket)
	if err != nil {
		t.Fatal(err)
	}
	defer l.Close()
	argv := strings.Fields(operations[7])
	for _, fail := range []bool{false, true} {
		go func() {
			conn, err := l.Accept()
			if err != nil {
				t.Error(err)
				return
			}
			respond(conn, func(got []string) ([]byte, error) {
				if !slices.Equal(got, argv) {
					t.Error("changed argv")
				}
				if fail {
					return nil, errors.New("host failed")
				}
				return []byte("payload"), nil
			})
		}()
		var out bytes.Buffer
		err := request(socket, argv, &out)
		if (err != nil) != fail || (fail && out.Len() != 0) || (!fail && out.String() != "payload") {
			t.Fatalf("unexpected result %v", err)
		}
	}
	c, s := net.Pipe()
	go respond(s, func([]string) ([]byte, error) { t.Error("unknown ID executed"); return nil, nil })
	c.Write([]byte{255})
	if n, _ := c.Read(make([]byte, 1)); n != 0 {
		t.Fatal("unknown ID returned data")
	}
	c.Close()
}

func TestRevisionDoesNotExposeConfig(t *testing.T) {
	dir := t.TempDir()
	input, output := filepath.Join(dir, "test"), filepath.Join(dir, "digest")
	last := ""
	for _, line := range []string{"synthetic1", "synthetic2"} {
		if err := os.WriteFile(input, []byte(line), 0600); err != nil {
			t.Fatal(err)
		}
		if err := revision(input, output); err != nil {
			t.Fatal(err)
		}
		data, err := os.ReadFile(output)
		if err != nil || len(data) != 64 || strings.Contains(string(data), "synthetic") || last == string(data) {
			t.Fatal("bad revision")
		}
		last = string(data)
		old, err := os.Stat(output)
		if err != nil {
			t.Fatal(err)
		}
		if err := revision(input, output); err != nil {
			t.Fatal(err)
		}
		current, err := os.Stat(output)
		if err != nil || !os.SameFile(old, current) {
			t.Fatal("unchanged content was rewritten")
		}
	}
}
