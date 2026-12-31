package api

import (
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"testing"
)

func TestAppFeed(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{"appcast.xml", "WalkingPad-7.zip", "source"} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(name), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	h := New(Config{Token: "secret", RequireToken: true, AppFeedDir: dir}, Deps{}).Handler()

	cases := []struct {
		name, path, auth string
		want             int
	}{
		{"appcast", "/app/appcast.xml", "Bearer secret", http.StatusOK},
		{"archive", "/app/WalkingPad-7.zip", "Bearer secret", http.StatusOK},
		{"no token", "/app/appcast.xml", "", http.StatusUnauthorized},
		{"other file in the folder", "/app/source", "Bearer secret", http.StatusNotFound},
		{"missing archive", "/app/WalkingPad-8.zip", "Bearer secret", http.StatusNotFound},
		{"escape", "/app/..%2Fappcast.xml", "Bearer secret", http.StatusNotFound},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			r := httptest.NewRequest(http.MethodGet, tc.path, nil)
			if tc.auth != "" {
				r.Header.Set("Authorization", tc.auth)
			}
			w := httptest.NewRecorder()
			h.ServeHTTP(w, r)
			if w.Code != tc.want {
				t.Fatalf("%s: got %d, want %d", tc.path, w.Code, tc.want)
			}
		})
	}
}
