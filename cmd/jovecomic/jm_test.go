package main

import (
	"flag"
	"slices"
	"testing"
)

func TestJMNativeFlags(t *testing.T) {
	for _, tc := range []struct {
		args           []string
		provider       string
		key, ok, media bool
	}{
		{nil, "", false, true, false},
		{nil, "http://127.0.0.1:8765", true, true, false},
		{[]string{"--jm"}, "", false, true, false},
		{[]string{"--jm", "--jm-media"}, "", false, true, true},
		{[]string{"--jm", "--jm-media", "--jm-login", "--jm-allow-write", "checkin,favorite"}, "", false, true, true},
		{[]string{"--jm-login"}, "", false, false, false},
		{[]string{"--jm-media"}, "", false, false, false},
		{[]string{"--jm"}, "http://127.0.0.1:8765", false, false, false},
		{[]string{"--jm"}, "", true, false, false},
		{[]string{"--jm", "--jm-allow-write=checkin"}, "", false, false, false},
		{[]string{"--jm", "--jm-login", "--jm-allow-write=all"}, "", false, false, false},
	} {
		var opts jmFlags
		fs := flag.NewFlagSet("jm", flag.ContinueOnError)
		opts.register(fs)
		if err := fs.Parse(tc.args); err != nil {
			t.Fatal(err)
		}
		c, err := opts.build(tc.provider, tc.key)
		if (err == nil) != tc.ok || c.IsNative() != (tc.ok && opts.enabled) || c.MediaEnabled() != tc.media {
			t.Fatalf("参数 %q 返回不符: %v", tc.args, err)
		}
		if c != nil {
			s := c.Status(t.Context())
			if s.State != "unlinked" || s.Account != "" || slices.Contains(s.Capabilities, "images") != tc.media || slices.Contains(s.Capabilities, "link") {
				t.Fatalf("启动不能自动关联: %+v", s)
			}
		}
	}
}
