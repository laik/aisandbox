// Expose only this loopback port. The browser-facing proxy authenticates the
// user and supplies a service-specific capability. OpenCode never receives it.
package main

import (
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"strings"
	"time"
)

func main() {
	if len(os.Args) != 2 {
		log.Fatal("expected a SHA256 digest")
	}
	digest, err := hex.DecodeString(os.Args[1])
	if err != nil || len(digest) != sha256.Size {
		log.Fatal("invalid digest")
	}
	target, _ := url.Parse("http://127.0.0.1:4096")
	proxy := httputil.NewSingleHostReverseProxy(target)
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		sum := sha256.Sum256([]byte(token))
		if !ok || subtle.ConstantTimeCompare(sum[:], digest) != 1 {
			http.Error(w, "Authentication required", http.StatusUnauthorized)
			return
		}
		r.Header.Del("Authorization")
		r.Header.Del("Cookie")
		r.Host = target.Host
		proxy.ServeHTTP(w, r)
	})
	server := &http.Server{Addr: "127.0.0.1:4097", Handler: handler, ReadHeaderTimeout: 10 * time.Second}
	log.Fatal(server.ListenAndServe())
}
