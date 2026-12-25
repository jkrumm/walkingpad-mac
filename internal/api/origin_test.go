package api

import (
	"net"
	"net/http"
	"strings"
	"testing"
)

// The loopback listener takes commands without a token, so it refuses what a
// web page in a local browser would send. "{port}" in a Host is the rig's port.
func TestLocalListenerRefusesBrowsers(t *testing.T) {
	const speed = `{"speed_kmh":3}`
	tests := []struct {
		name, method, path, host string
		header                   map[string]string
		want                     int
	}{
		{"post with neither header", "POST", "/speed", "", nil, 200},
		{"post to localhost", "POST", "/speed", "localhost:{port}", nil, 200},
		{"post with sec-fetch-site none", "POST", "/speed", "", map[string]string{"Sec-Fetch-Site": "none"}, 200},
		{"post with sec-fetch-site same-origin", "POST", "/speed", "", map[string]string{"Sec-Fetch-Site": "same-origin"}, 200},
		{"get health", "GET", "/health", "", nil, 200},
		{"get status", "GET", "/status", "", nil, 200},
		{"post with foreign origin", "POST", "/speed", "", map[string]string{"Origin": "https://example.com"}, 403},
		{"post with null origin", "POST", "/stop", "", map[string]string{"Origin": "null"}, 403},
		{"post cross-site", "POST", "/start", "", map[string]string{"Sec-Fetch-Site": "cross-site"}, 403},
		{"post same-site", "POST", "/pref/start-speed", "", map[string]string{"Sec-Fetch-Site": "same-site"}, 403},
		{"options preflight", "OPTIONS", "/speed", "", map[string]string{"Origin": "https://example.com"}, 403},
		{"post with foreign host", "POST", "/speed", "example.com:{port}", nil, 403},
		{"post with another port", "POST", "/speed", "127.0.0.1:1", nil, 403},
		{"post without a port", "POST", "/speed", "localhost", nil, 403},
		{"get status with foreign host", "GET", "/status", "example.com:{port}", nil, 403},
		{"get health with foreign host", "GET", "/health", "example.com", nil, 403},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			r := newRig(t, "")
			body := strings.NewReader("")
			if tt.method == "POST" {
				body = strings.NewReader(speed)
			}
			req, err := http.NewRequest(tt.method, r.srv.URL+tt.path, body)
			if err != nil {
				t.Fatal(err)
			}
			_, port, err := net.SplitHostPort(req.URL.Host)
			if err != nil {
				t.Fatal(err)
			}
			req.Host = strings.ReplaceAll(tt.host, "{port}", port)
			for k, v := range tt.header {
				req.Header.Set(k, v)
			}
			resp, err := http.DefaultClient.Do(req)
			if err != nil {
				t.Fatal(err)
			}
			_ = resp.Body.Close()
			if resp.StatusCode != tt.want {
				t.Errorf("status = %d, want %d", resp.StatusCode, tt.want)
			}
			r.ctrl.mu.Lock()
			defer r.ctrl.mu.Unlock()
			calls := len(r.ctrl.startVals) + r.ctrl.stopCalls + len(r.ctrl.speedVals) + len(r.ctrl.prefVals)
			if tt.want == 403 && calls != 0 {
				t.Errorf("refused request reached the controller %d times", calls)
			}
		})
	}
}
