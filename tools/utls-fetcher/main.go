// libfetcher.so — uTLS fetcher for HarmonyOS (openharmony/arm64).
//
// Narrow C ABI for the NAPI bridge:
//
//	Fetch(url, referer, cookie, ua) -> char* result text (free with FetchFree)
//	FetchToFile(url, referer, cookie, ua, destPath) -> char* result text
//	FetchFree(p)
//	ResetPool()  (r602: drop every shared client/pool; app calls on
//	              network switch so no request reuses a dead-network conn)
//
// r532: FetchToFile is the production sibling of Fetch — same Chrome_152
// profile, same header shape, same redirect cap, but the body is streamed
// to destPath (never held whole in memory), the timeout is 120 s (a full
// media segment, not a probe), and the result text reports STATUS / BYTES
// (bytes actually written to disk) instead of BODY_BYTES / BODY_HEAD. The
// destination file is only created once a 2xx response is in hand; on any
// failure it is removed again, so a failed segment never leaves a partial
// file behind for the caller to mistake for a good one.
//
// The request is a single GET issued through bogdanfinn/tls-client using
// the Chrome_152 fingerprint profile (uTLS ClientHello + fhttp HTTP/2
// behaviour). The only headers sent are the ones passed in (User-Agent,
// Referer, Cookie — each only when non-empty), mirroring the wire shape of
// the player request this fetcher impersonates. Redirects are followed at
// most 3 times. The result is plain text:
//
//	PROFILE: Chrome_152 (tls-client v1.16.0)
//	CERT_RELAXED: <0/1>         (r535: 1 when the first attempt died on an
//	                             x509 verification error and the request was
//	                             retried once with InsecureSkipVerify)
//	STATUS: <http status code, 0 on transport error>
//	FINAL_URL: <url after redirects>
//	BODY_BYTES: <bytes read, capped>
//	BODY_HEAD: <first ~200 bytes of body as text>
//	ERROR: <message>            (only when something failed)
//
// r535: cert retry. Some CDN edge pools are inconsistent: this client's own
// DNS can land on an edge that presents a certificate for a different
// tenant's domains (2026-12-09 device log: c.surrit.com answered with a
// cert for *.ks-cdn.com / *.cntv.kcdnvip.com, x509 hostname failure on
// every segment, while the browser/proxy path landed on healthy edges).
// A verification failure is therefore not proof the origin is wrong — it
// is proof this edge is. On an x509 verification error only, retry the
// request once with certificate verification skipped and flag the result
// with CERT_RELAXED: 1 so the caller can log the relaxation loudly. Any
// other error keeps the original behaviour exactly.
package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"os"
	"strings"
	"sync"
	"time"
	"unsafe"

	http "github.com/bogdanfinn/fhttp"
	tlsclient "github.com/bogdanfinn/tls-client"
	"github.com/bogdanfinn/tls-client/profiles"
)

const (
	profileName     = "Chrome_152"
	maxBodyRead     = 4 << 20 // 4 MiB cap on the diagnostic body read
	headBytes       = 200
	timeoutSecs     = 30
	maxRedirects    = 3
	fileTimeoutSecs = 120 // r532: per-segment budget for FetchToFile
)

func goStr(p *C.char) string {
	if p == nil {
		return ""
	}
	return C.GoString(p)
}

// headText renders the first n bytes of b as printable text, escaping
// non-printable bytes as \xNN so binary segment data stays readable.
func headText(b []byte) string {
	if len(b) > headBytes {
		b = b[:headBytes]
	}
	var sb strings.Builder
	for _, c := range b {
		if c >= 0x20 && c < 0x7f {
			sb.WriteByte(c)
		} else if c == '\n' {
			sb.WriteString(`\n`)
		} else if c == '\r' {
			sb.WriteString(`\r`)
		} else if c == '\t' {
			sb.WriteString(`\t`)
		} else {
			fmt.Fprintf(&sb, `\x%02x`, c)
		}
	}
	return sb.String()
}

// newClient builds a tls-client: Chrome_152 fingerprint profile and the
// redirect cap (at most maxRedirects follows — CheckRedirect runs before
// each follow with via = requests made so far, so len(via) > 3 is the
// would-be 4th follow). insecure=true skips certificate verification
// (r535 cert retry only — see isCertVerifyError).
//
// r588: explicit transport pool options. HTTP/2 is already the default
// for the Chrome_152 profile (WithForceHttp1 is never set; tls-client has
// no stdlib ForceAttemptHTTP2 knob), so the win here is keep-alive reuse:
// MaxIdleConnsPerHost 16 / IdleConnTimeout 30 s / MaxIdleConns 64, so
// segment fetches to the same CDN host reuse pooled HTTP/2 connections
// instead of paying a fresh TLS handshake per segment. No cookie jar is
// configured (tls-client only installs one via WithCookieJar), so sharing
// a client across requests cannot leak cookies between callers — each
// request carries exactly its own headers.
func newClient(timeout int, insecure bool) (tlsclient.HttpClient, error) {
	idleTimeout := 30 * time.Second
	opts := []tlsclient.HttpClientOption{
		tlsclient.WithTimeoutSeconds(timeout),
		tlsclient.WithClientProfile(profiles.Chrome_152),
		tlsclient.WithTransportOptions(&tlsclient.TransportOptions{
			MaxIdleConns:        64,
			MaxIdleConnsPerHost: 16,
			IdleConnTimeout:     &idleTimeout,
		}),
		tlsclient.WithCustomRedirectFunc(func(req *http.Request, via []*http.Request) error {
			if len(via) > maxRedirects {
				return fmt.Errorf("redirect limit exceeded (max %d)", maxRedirects)
			}
			return nil
		}),
	}
	if insecure {
		opts = append(opts, tlsclient.WithInsecureSkipVerify())
	}
	return tlsclient.NewHttpClient(tlsclient.NewNoopLogger(), opts...)
}

// r588: shared client singletons, one per (timeout, insecure) tier —
// Fetch (30 s), FetchToFile (120 s), and each tier's cert-relaxed twin.
// Previously doOnce built a fresh client per segment and threw its
// connection pool away with it, so every segment paid full TCP+TLS+
// HTTP/2 setup. tls-client's Do wraps an fhttp Client, which like the
// stdlib http.Client is safe for concurrent use by multiple goroutines;
// the pool inside is the shared state and it is built for exactly that.
// A construction error is not cached: the next caller retries the build.
type clientTier struct {
	timeout  int
	insecure bool
}

var (
	sharedClientsMu sync.Mutex
	sharedClients   = make(map[clientTier]tlsclient.HttpClient)
	// r602: pool generation — bumped whenever the shared pool is dropped
	// (network switch via ResetPool, or an EOF/conn-reuse failure proved
	// the pooled connections stale). In-flight requests keep the client
	// they started with; only new attempts build fresh pools.
	poolGeneration uint64
)

// resetSharedPool drops every shared client (and with it every pooled
// idle connection). Safe concurrently with in-flight requests: they hold
// their own client reference and finish (or EOF-retry fresh) on it.
func resetSharedPool() {
	sharedClientsMu.Lock()
	sharedClients = make(map[clientTier]tlsclient.HttpClient)
	poolGeneration++
	sharedClientsMu.Unlock()
}

//export ResetPool
func ResetPool() {
	resetSharedPool()
}

func sharedClient(timeout int, insecure bool) (tlsclient.HttpClient, error) {
	key := clientTier{timeout: timeout, insecure: insecure}
	sharedClientsMu.Lock()
	defer sharedClientsMu.Unlock()
	if c, ok := sharedClients[key]; ok {
		return c, nil
	}
	c, err := newClient(timeout, insecure)
	if err != nil {
		return nil, err
	}
	sharedClients[key] = c
	return c, nil
}

// isCertVerifyError reports whether err is an x509 certificate
// verification failure (hostname mismatch, unknown authority, invalid
// cert) anywhere in its wrap chain — including the url.Error and
// tls.CertificateVerificationError wrappers the stdlib adds, and the
// string form utls surfaces when it builds the error itself.
func isCertVerifyError(err error) bool {
	if err == nil {
		return false
	}
	var hostErr *x509.HostnameError
	var invErr *x509.CertificateInvalidError
	var authErr *x509.UnknownAuthorityError
	if errors.As(err, &hostErr) || errors.As(err, &invErr) || errors.As(err, &authErr) {
		return true
	}
	return strings.Contains(err.Error(), "failed to verify certificate")
}

// isConnReuseError reports whether err smells like a stale pooled
// connection being reused after the peer (or a network switch) killed
// it: unexpected EOF / EOF mid-body, reset/broken pipe, server-closed
// idle conn, HTTP/2 GOAWAY/stream-closed. 2026-12-14 device log: a
// network switch at 10:10:19 made six in-flight segments die with
// "unexpected EOF" on pooled conns and fall back to passive sniffing.
// Timeouts and cert errors are NOT in this class (no fast retry).
func isConnReuseError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, io.EOF) || errors.Is(err, io.ErrUnexpectedEOF) {
		return true
	}
	m := strings.ToLower(err.Error())
	for _, frag := range []string{
		"unexpected eof", "connection reset", "broken pipe",
		"server closed idle connection", "connection closed",
		"http2: client connection lost", "goaway", "stream closed",
		"use of closed network connection",
	} {
		if strings.Contains(m, frag) {
			return true
		}
	}
	return m == "eof" || strings.HasSuffix(m, ": eof")
}

// doOnce performs one full attempt (shared client + request + Do) and
// returns the response with the body still open. Error strings keep the
// pre-r535 shapes ("client init: …", "new request: …", bare Do error).
// r602: fresh=true builds a throwaway client with an empty pool (EOF
// retry — never reuse the pool that just proved stale).
func doOnce(url, referer, cookie, ua string, timeout int, insecure bool, fresh bool) (*http.Response, error) {
	var client tlsclient.HttpClient
	var err error
	if fresh {
		client, err = newClient(timeout, insecure)
	} else {
		client, err = sharedClient(timeout, insecure)
	}
	if err != nil {
		return nil, fmt.Errorf("client init: %v", err)
	}
	req, err := newRequest(url, referer, cookie, ua)
	if err != nil {
		return nil, fmt.Errorf("new request: %v", err)
	}
	return client.Do(req)
}

// doWithCertRetry runs the verifying attempt; only an x509 verification
// failure earns one relaxed (InsecureSkipVerify) retry, whose outcome
// then replaces the first attempt's. Returns the response (body open),
// the final error, and whether the relaxed retry was used.
func doWithCertRetry(url, referer, cookie, ua string, timeout int, fresh bool) (*http.Response, error, bool) {
	resp, err := doOnce(url, referer, cookie, ua, timeout, false, fresh)
	if err == nil || !isCertVerifyError(err) {
		return resp, err, false
	}
	resp2, err2 := doOnce(url, referer, cookie, ua, timeout, true, fresh)
	if err2 != nil {
		return nil, err2, true
	}
	return resp2, nil, true
}

// newRequest builds the GET with exactly the caller's headers — each of
// User-Agent / Referer / Cookie only when non-empty. r530: no Range header
// — the player's own segment requests carry only UA + Referer, and both
// fetch flavours must match that wire shape exactly.
func newRequest(url, referer, cookie, ua string) (*http.Request, error) {
	req, err := http.NewRequest(http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	if ua != "" {
		req.Header.Set("User-Agent", ua)
	}
	if referer != "" {
		req.Header.Set("Referer", referer)
	}
	if cookie != "" {
		req.Header.Set("Cookie", cookie)
	}
	return req, nil
}

// doFetch is doFetchOnce plus the r602 EOF fast retry: a conn-reuse
// failure drops the shared pool and retries this request once on a
// fresh client; the result text gains RETRIED_EOF: 1 when that fired.
func doFetch(url, referer, cookie, ua string) string {
	text, connErr := doFetchOnce(url, referer, cookie, ua, false)
	if !connErr {
		return text
	}
	resetSharedPool()
	text2, _ := doFetchOnce(url, referer, cookie, ua, true)
	return strings.Replace(text2, "CERT_RELAXED:", "RETRIED_EOF: 1\nCERT_RELAXED:", 1)
}

func doFetchOnce(url, referer, cookie, ua string, fresh bool) (string, bool) {
	var out strings.Builder
	fmt.Fprintf(&out, "PROFILE: %s (tls-client v1.16.0)\n", profileName)

	if url == "" {
		out.WriteString("CERT_RELAXED: 0\nSTATUS: 0\nERROR: empty url\n")
		return out.String(), false
	}

	resp, err, relaxed := doWithCertRetry(url, referer, cookie, ua, timeoutSecs, fresh)
	if relaxed {
		out.WriteString("CERT_RELAXED: 1\n")
	} else {
		out.WriteString("CERT_RELAXED: 0\n")
	}
	if err != nil {
		fmt.Fprintf(&out, "STATUS: 0\nERROR: %v\n", err)
		return out.String(), isConnReuseError(err)
	}
	defer resp.Body.Close()

	body, readErr := io.ReadAll(io.LimitReader(resp.Body, maxBodyRead))
	fmt.Fprintf(&out, "STATUS: %d\n", resp.StatusCode)
	if resp.Request != nil && resp.Request.URL != nil {
		fmt.Fprintf(&out, "FINAL_URL: %s\n", resp.Request.URL.String())
	}
	fmt.Fprintf(&out, "BODY_BYTES: %d\n", len(body))
	fmt.Fprintf(&out, "BODY_HEAD: %s\n", headText(body))
	if readErr != nil {
		fmt.Fprintf(&out, "ERROR: body read: %v\n", readErr)
		return out.String(), isConnReuseError(readErr)
	}
	return out.String(), false
}

//export Fetch
func Fetch(urlC, refererC, cookieC, uaC *C.char) *C.char {
	res := doFetch(goStr(urlC), goStr(refererC), goStr(cookieC), goStr(uaC))
	return C.CString(res)
}

// doFetchToFile is Fetch's production sibling (r532): same profile, same
// headers, same redirect cap, but a 120 s budget and the body streamed
// straight to destPath via io.Copy — a segment is never held in memory.
// The result text is:
//
//	PROFILE: Chrome_152 (tls-client v1.16.0)
//	CERT_RELAXED: <0/1>         (r535: same cert-retry semantics as Fetch)
//	STATUS: <http status code, 0 on transport error>
//	FINAL_URL: <url after redirects>
//	BYTES: <bytes written to destPath>
//	ERROR: <message>            (only when something failed)
//
// The file is created only after a 2xx response arrives; any failure
// (transport, non-2xx, write error) removes it again, so the caller can
// treat "STATUS 2xx and no ERROR" as "destPath holds the whole segment".
// doFetchToFile is doFetchToFileOnce plus the r602 EOF fast retry
// (same shape as doFetch): conn-reuse failure -> drop shared pool ->
// retry this segment once on a fresh client, RETRIED_EOF: 1 in text.
func doFetchToFile(url, referer, cookie, ua, destPath string) string {
	text, connErr := doFetchToFileOnce(url, referer, cookie, ua, destPath, false)
	if !connErr {
		return text
	}
	resetSharedPool()
	text2, _ := doFetchToFileOnce(url, referer, cookie, ua, destPath, true)
	return strings.Replace(text2, "CERT_RELAXED:", "RETRIED_EOF: 1\nCERT_RELAXED:", 1)
}

func doFetchToFileOnce(url, referer, cookie, ua, destPath string, fresh bool) (string, bool) {
	var out strings.Builder
	fmt.Fprintf(&out, "PROFILE: %s (tls-client v1.16.0)\n", profileName)

	if url == "" {
		out.WriteString("CERT_RELAXED: 0\nSTATUS: 0\nBYTES: 0\nERROR: empty url\n")
		return out.String(), false
	}
	if destPath == "" {
		out.WriteString("CERT_RELAXED: 0\nSTATUS: 0\nBYTES: 0\nERROR: empty destPath\n")
		return out.String(), false
	}

	resp, err, relaxed := doWithCertRetry(url, referer, cookie, ua, fileTimeoutSecs, fresh)
	if relaxed {
		out.WriteString("CERT_RELAXED: 1\n")
	} else {
		out.WriteString("CERT_RELAXED: 0\n")
	}
	if err != nil {
		fmt.Fprintf(&out, "STATUS: 0\nBYTES: 0\nERROR: %v\n", err)
		return out.String(), isConnReuseError(err)
	}
	defer resp.Body.Close()

	fmt.Fprintf(&out, "STATUS: %d\n", resp.StatusCode)
	if resp.Request != nil && resp.Request.URL != nil {
		fmt.Fprintf(&out, "FINAL_URL: %s\n", resp.Request.URL.String())
	}
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		fmt.Fprintf(&out, "BYTES: 0\nERROR: http status %d\n", resp.StatusCode)
		return out.String(), false
	}

	f, err := os.Create(destPath)
	if err != nil {
		fmt.Fprintf(&out, "BYTES: 0\nERROR: create dest: %v\n", err)
		return out.String(), false
	}
	n, copyErr := io.Copy(f, resp.Body)
	closeErr := f.Close()
	if copyErr != nil {
		os.Remove(destPath)
		fmt.Fprintf(&out, "BYTES: %d\nERROR: body write: %v\n", n, copyErr)
		return out.String(), isConnReuseError(copyErr)
	}
	if closeErr != nil {
		os.Remove(destPath)
		fmt.Fprintf(&out, "BYTES: %d\nERROR: close dest: %v\n", n, closeErr)
		return out.String(), false
	}
	fmt.Fprintf(&out, "BYTES: %d\n", n)
	return out.String(), false
}

//export FetchToFile
func FetchToFile(urlC, refererC, cookieC, uaC, destPathC *C.char) *C.char {
	res := doFetchToFile(goStr(urlC), goStr(refererC), goStr(cookieC), goStr(uaC), goStr(destPathC))
	return C.CString(res)
}

//export FetchFree
func FetchFree(p *C.char) {
	if p != nil {
		C.free(unsafe.Pointer(p))
	}
}

func main() {}
