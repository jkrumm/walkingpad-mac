package api

import (
	"net/http"
	"path/filepath"
	"regexp"
)

// appFeedFile names the only files the feed directory serves.
var appFeedFile = regexp.MustCompile(`^(appcast\.xml|WalkingPad-[0-9]+\.zip)$`)

// handleAppFeed serves the menu bar app its updates. The app checks the
// archive's EdDSA signature itself, so the host only hands the files out.
func (s *Server) handleAppFeed(w http.ResponseWriter, r *http.Request) {
	name := r.PathValue("file")
	if !appFeedFile.MatchString(name) {
		writeError(w, http.StatusNotFound, "not found")
		return
	}
	http.ServeFile(w, r, filepath.Join(s.cfg.AppFeedDir, name))
}
