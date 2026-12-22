package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"
)

const device = "/apns/00fc13adff785122b4ad28809a3420982341241421348097878e577c991de8f0"

// A relay in front of a pretend Apple that answers with status and reason.
func setup(t *testing.T, status int, reason string) (*relay, *http.Request, *[]byte) {
	t.Helper()
	made, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(made)
	if err != nil {
		t.Fatal(err)
	}
	key, err := parseKey(pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der}))
	if err != nil {
		t.Fatal(err)
	}

	got, body := new(http.Request), new([]byte)
	apple := httptest.NewUnstartedServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		*got = *req
		*body, _ = io.ReadAll(req.Body)
		w.WriteHeader(status)
		if reason != "" {
			_ = json.NewEncoder(w).Encode(map[string]string{"reason": reason})
		}
	}))
	apple.EnableHTTP2 = true
	apple.StartTLS()
	t.Cleanup(apple.Close)
	r := &relay{
		apnsURL: apple.URL, topic: "com.example.app", keyID: "KEY1234567", teamID: "TEAM123456",
		key: key, client: apple.Client(), limit: 100,
	}
	return r, got, body
}

func send(r *relay, path, message string, headers map[string]string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(message))
	req.Header.Set("Content-Encoding", "aes128gcm")
	req.Header.Set("TTL", "86400")
	for name, value := range headers {
		req.Header.Set(name, value)
	}
	w := httptest.NewRecorder()
	r.routes().ServeHTTP(w, req)
	return w
}

func TestPassesTheMessageOn(t *testing.T) {
	r, got, body := setup(t, 200, "")
	w := send(r, device+"/account-1", "sealed", map[string]string{"Urgency": "high"})
	if w.Code != http.StatusCreated {
		t.Fatalf("got %d: %s", w.Code, w.Body)
	}
	if got.ProtoMajor != 2 || got.URL.Path != "/3/device/"+strings.TrimPrefix(device, "/apns/") {
		t.Errorf("%s %s", got.Proto, got.URL.Path)
	}
	for name, want := range map[string]string{
		"apns-topic": "com.example.app", "apns-push-type": "alert", "apns-priority": "10", "apns-collapse-id": "",
	} {
		if value := got.Header.Get(name); value != want {
			t.Errorf("%s: %q", name, value)
		}
	}
	expires, _ := strconv.ParseInt(got.Header.Get("apns-expiration"), 10, 64)
	if left := expires - time.Now().Unix(); left < 86390 || left > 86400 {
		t.Errorf("expires in %d", left)
	}

	var n notification
	if err := json.Unmarshal(*body, &n); err != nil {
		t.Fatal(err)
	}
	if message, _ := base64.StdEncoding.DecodeString(n.Message); string(message) != "sealed" {
		t.Errorf("message: %q", message)
	}
	if n.Account != "account-1" || n.APS.MutableContent != 1 {
		t.Errorf("%+v", n)
	}

	parts := strings.Split(strings.TrimPrefix(got.Header.Get("authorization"), "bearer "), ".")
	signature, _ := base64.RawURLEncoding.DecodeString(parts[2])
	hash := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	x, y := new(big.Int).SetBytes(signature[:32]), new(big.Int).SetBytes(signature[32:])
	if !ecdsa.Verify(&r.key.PublicKey, hash[:], x, y) {
		t.Error("bad signature")
	}
}

func TestTellsTheServerWhatAppleSaid(t *testing.T) {
	for _, c := range []struct {
		status int
		reason string
		want   int
		retry  string
	}{
		{410, "Unregistered", 410, ""},
		{400, "BadDeviceToken", 410, ""},
		// The relay's own mistakes must not cost anybody their subscription.
		{400, "DeviceTokenNotForTopic", 400, ""},
		{403, "InvalidProviderToken", 503, "900"},
		{429, "TooManyRequests", 429, "60"},
		{500, "InternalServerError", 503, "900"},
	} {
		r, _, _ := setup(t, c.status, c.reason)
		w := send(r, device, "sealed", nil)
		if w.Code != c.want || w.Header().Get("Retry-After") != c.retry {
			t.Errorf("%s: %d, retry after %q", c.reason, w.Code, w.Header().Get("Retry-After"))
		}
	}
}

func TestRefusesWhatIsNotAPush(t *testing.T) {
	r, got, _ := setup(t, 200, "")
	for _, c := range []struct {
		path, message string
		headers       map[string]string
		want          int
	}{
		{"/apns/not-hex", "sealed", nil, 404},
		{device + "/a%2Fb", "sealed", nil, 404},
		{device, "sealed", map[string]string{"Content-Encoding": "aesgcm"}, 415},
		{device, "sealed", map[string]string{"TTL": "soon"}, 400},
		{device, "", nil, 400},
		{device, strings.Repeat("x", 4097), nil, 413},
		// Fits Web Push, but not Apple once encoded.
		{device, strings.Repeat("x", 3500), nil, 413},
	} {
		if w := send(r, c.path, c.message, c.headers); w.Code != c.want {
			t.Errorf("%s %v: %d, not %d", c.path, c.headers, w.Code, c.want)
		}
	}
	if got.URL != nil {
		t.Error("something reached Apple")
	}
}

func TestLimitsEachServer(t *testing.T) {
	r, _, _ := setup(t, 200, "")
	r.limit, r.trustProxy = 1, true
	// Far from the turn of a minute, when counting starts over.
	r.minute, r.requests = time.Now().Unix()/60, map[string]int{}
	one := map[string]string{"X-Forwarded-For": "198.51.100.1"}
	// A made-up address in front doesn't help.
	again := map[string]string{"X-Forwarded-For": "203.0.113.9, 198.51.100.1"}
	other := map[string]string{"X-Forwarded-For": "198.51.100.2"}
	codes := []int{send(r, device, "x", one).Code, send(r, device, "x", again).Code, send(r, device, "x", other).Code}
	if codes[0] != 201 || codes[1] != 429 || codes[2] != 201 {
		t.Error(codes)
	}
}
