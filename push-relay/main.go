// Command push-relay passes Web Push messages on to Apple, whose phones take
// notifications from nobody else. The message stays encrypted for the device:
// the relay can't read it, and keeps nothing.
package main

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"log"
	"net/http"
	"net/netip"
	"os"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	// Apple's limit for the whole notification, and what Web Push allows.
	maxBytes = 4096
	maxTTL   = 30 * 24 * 60 * 60
	// Apple wants a new token at most every 20 minutes and at least every 60.
	tokenAge = 40 * time.Minute
)

var (
	deviceToken = regexp.MustCompile(`^[0-9a-fA-F]{16,200}$`)
	label       = regexp.MustCompile(`^[A-Za-z0-9_-]{1,64}$`)
)

type relay struct {
	apnsURL, topic, keyID, teamID string
	key                           *ecdsa.PrivateKey
	client                        *http.Client
	limit                         int
	trustProxy                    bool

	mu       sync.Mutex
	jwt      string
	jwtMade  time.Time
	minute   int64
	requests map[string]int
}

type notification struct {
	APS struct {
		Alert struct {
			Title string `json:"title"`
		} `json:"alert"`
		Sound          string `json:"sound"`
		MutableContent int    `json:"mutable-content"`
	} `json:"aps"`
	// The encrypted message (RFC 8291, aes128gcm), and the last part of the
	// address, which tells the app whose keys open it.
	Message string `json:"message"`
	Account string `json:"account,omitempty"`
}

func (r *relay) routes() http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("POST /apns/{token}", r.push)
	mux.HandleFunc("POST /apns/{token}/{account}", r.push)
	mux.HandleFunc("GET /health", func(w http.ResponseWriter, _ *http.Request) { io.WriteString(w, "ok\n") })
	return mux
}

func (r *relay) push(w http.ResponseWriter, req *http.Request) {
	if !r.allowed(r.sender(req)) {
		refuse(w, http.StatusTooManyRequests, 60, "too many requests")
		return
	}

	token, account := req.PathValue("token"), req.PathValue("account")
	if !deviceToken.MatchString(token) || (account != "" && !label.MatchString(account)) {
		refuse(w, http.StatusNotFound, 0, "not a device address")
		return
	}
	if req.Header.Get("Content-Encoding") != "aes128gcm" {
		refuse(w, http.StatusUnsupportedMediaType, 0, "only aes128gcm is supported")
		return
	}
	ttl, err := strconv.Atoi(req.Header.Get("TTL"))
	if err != nil || ttl < 0 {
		refuse(w, http.StatusBadRequest, 0, "a TTL header is required")
		return
	}
	body, err := io.ReadAll(http.MaxBytesReader(w, req.Body, maxBytes))
	if tooBig := new(http.MaxBytesError); errors.As(err, &tooBig) {
		refuse(w, http.StatusRequestEntityTooLarge, 0, "message too large")
		return
	} else if err != nil || len(body) == 0 {
		refuse(w, http.StatusBadRequest, 0, "no message")
		return
	}

	n := notification{Message: base64.StdEncoding.EncodeToString(body), Account: account}
	// Shown only if the app fails to open the message.
	n.APS.Alert.Title = "New notification"
	n.APS.Sound = "default"
	n.APS.MutableContent = 1
	payload, err := json.Marshal(n)
	if err != nil || len(payload) > maxBytes {
		refuse(w, http.StatusRequestEntityTooLarge, 0, "message too large for Apple")
		return
	}

	headers := map[string]string{
		"apns-topic":      r.topic,
		"apns-push-type":  "alert",
		"apns-priority":   "5",
		"apns-expiration": "0",
	}
	if req.Header.Get("Urgency") == "high" {
		headers["apns-priority"] = "10"
	}
	if ttl > 0 {
		headers["apns-expiration"] = strconv.FormatInt(time.Now().Unix()+int64(min(ttl, maxTTL)), 10)
	}
	if topic := req.Header.Get("Topic"); label.MatchString(topic) {
		headers["apns-collapse-id"] = topic
	}
	r.forward(w, token, payload, headers)
}

func (r *relay) forward(w http.ResponseWriter, token string, payload []byte, headers map[string]string) {
	jwt, err := r.providerToken()
	if err != nil {
		log.Printf("could not sign for Apple: %v", err)
		refuse(w, http.StatusServiceUnavailable, 900, "relay error")
		return
	}
	// Not tied to the sender's connection: Apple may have taken it already.
	req, err := http.NewRequest(http.MethodPost, r.apnsURL+"/3/device/"+token, bytes.NewReader(payload))
	if err != nil {
		refuse(w, http.StatusBadRequest, 0, "not a device address")
		return
	}
	req.Header.Set("authorization", "bearer "+jwt)
	for name, value := range headers {
		req.Header.Set(name, value)
	}

	res, err := r.client.Do(req)
	if err != nil {
		// The error holds the address, which holds the device's token.
		log.Printf("Apple can't be reached: %v", errors.Unwrap(err))
		refuse(w, http.StatusServiceUnavailable, 60, "Apple can't be reached")
		return
	}
	defer res.Body.Close()
	var answer struct {
		Reason string `json:"reason"`
	}
	// An empty body on success.
	_ = json.NewDecoder(io.LimitReader(res.Body, maxBytes)).Decode(&answer)

	switch {
	case res.StatusCode == http.StatusOK:
		w.WriteHeader(http.StatusCreated)
	case res.StatusCode == http.StatusGone || answer.Reason == "BadDeviceToken":
		refuse(w, http.StatusGone, 0, "the device is gone")
	case res.StatusCode == http.StatusTooManyRequests:
		refuse(w, http.StatusTooManyRequests, 60, "too many requests")
	case res.StatusCode == http.StatusRequestEntityTooLarge:
		refuse(w, http.StatusRequestEntityTooLarge, 0, "message too large for Apple")
	case answer.Reason == "DeviceTokenNotForTopic":
		refuse(w, http.StatusBadRequest, 0, "the device belongs to another app")
	default:
		// Apple is down, or the relay's key or topic is wrong. The sender keeps
		// the message for later either way.
		log.Printf("Apple answered %d %s", res.StatusCode, answer.Reason)
		refuse(w, http.StatusServiceUnavailable, 900, "Apple refused the relay")
	}
}

func refuse(w http.ResponseWriter, status, retryAfter int, why string) {
	if retryAfter > 0 {
		w.Header().Set("Retry-After", strconv.Itoa(retryAfter))
	}
	http.Error(w, why, status)
}

// The address of the server that sends, as the unit to limit.
func (r *relay) sender(req *http.Request) string {
	address := req.RemoteAddr
	if port, err := netip.ParseAddrPort(address); err == nil {
		address = port.Addr().String()
	}
	if r.trustProxy {
		// The last one was added by our own proxy; the rest is the sender's word.
		hops := strings.Split(strings.Join(req.Header.Values("X-Forwarded-For"), ","), ",")
		address = strings.TrimSpace(hops[len(hops)-1])
	}
	ip, err := netip.ParseAddr(address)
	if err != nil {
		return "unknown"
	}
	ip = ip.Unmap()
	if ip.Is6() {
		// One server usually has a whole /64.
		prefix, _ := ip.Prefix(64)
		return prefix.String()
	}
	return ip.String()
}

// shortcut: counted in memory, by the minute. Share it if the relay ever runs
// on more than one machine.
func (r *relay) allowed(sender string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if now := time.Now().Unix() / 60; now != r.minute {
		r.minute, r.requests = now, map[string]int{}
	}
	r.requests[sender]++
	return r.requests[sender] <= r.limit
}

func (r *relay) providerToken() (string, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.jwt != "" && time.Since(r.jwtMade) < tokenAge {
		return r.jwt, nil
	}
	now := time.Now()
	encode := base64.RawURLEncoding.EncodeToString
	signed := encode(fmt.Appendf(nil, `{"alg":"ES256","kid":%q}`, r.keyID)) + "." +
		encode(fmt.Appendf(nil, `{"iss":%q,"iat":%d}`, r.teamID, now.Unix()))
	hash := sha256.Sum256([]byte(signed))
	x, y, err := ecdsa.Sign(rand.Reader, r.key, hash[:])
	if err != nil {
		return "", err
	}
	signature := append(x.FillBytes(make([]byte, 32)), y.FillBytes(make([]byte, 32))...)
	r.jwt, r.jwtMade = signed+"."+encode(signature), now
	return r.jwt, nil
}

func parseKey(text []byte) (*ecdsa.PrivateKey, error) {
	block, _ := pem.Decode(text)
	if block == nil {
		return nil, errors.New("not a .p8 file")
	}
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	if err != nil {
		return nil, err
	}
	key, ok := parsed.(*ecdsa.PrivateKey)
	if !ok || key.Curve != elliptic.P256() {
		return nil, errors.New("not an APNs key")
	}
	return key, nil
}

func required(name string) string {
	value := os.Getenv(name)
	if value == "" {
		log.Fatalf("%s is not set, see the README", name)
	}
	return value
}

func main() {
	text, err := os.ReadFile(required("APNS_KEY_FILE"))
	if err != nil {
		log.Fatal(err)
	}
	key, err := parseKey(text)
	if err != nil {
		log.Fatalf("APNS_KEY_FILE: %v", err)
	}
	limit := 3000
	if value := os.Getenv("REQUESTS_PER_MINUTE"); value != "" {
		if limit, err = strconv.Atoi(value); err != nil || limit < 1 {
			log.Fatal("REQUESTS_PER_MINUTE must be a positive number")
		}
	}
	r := &relay{
		apnsURL:    "https://api.push.apple.com",
		topic:      required("APNS_TOPIC"),
		keyID:      required("APNS_KEY_ID"),
		teamID:     required("APNS_TEAM_ID"),
		key:        key,
		client:     &http.Client{Timeout: 10 * time.Second},
		limit:      limit,
		trustProxy: os.Getenv("TRUST_PROXY") == "true",
	}
	if os.Getenv("APNS_SANDBOX") == "true" {
		r.apnsURL = "https://api.sandbox.push.apple.com"
	}
	server := &http.Server{
		Addr:         ":8080",
		Handler:      r.routes(),
		ReadTimeout:  10 * time.Second,
		WriteTimeout: 30 * time.Second,
		IdleTimeout:  2 * time.Minute,
	}
	log.Printf("passing messages for %s on to %s", r.topic, r.apnsURL)
	log.Fatal(server.ListenAndServe())
}
