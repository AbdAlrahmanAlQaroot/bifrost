package utils

import (
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"testing"

	"github.com/bytedance/sonic"
	"github.com/maximhq/bifrost/core/schemas"
)

// TestPayloadParseErrorQuotesNoPayload: the description of a failed parse names
// the error's type and the payload's length, never the payload or the parser's
// text, and does not wrap the parser error.
func TestPayloadParseErrorQuotesNoPayload(t *testing.T) {
	payload := []byte(`{"bytes": secret-marker-81 not json`)
	var v map[string]any
	parseErr := sonic.Unmarshal(payload, &v)
	if parseErr == nil || !strings.Contains(parseErr.Error(), "secret-marker-81") {
		t.Fatalf("the parser error is expected to quote the payload: %v", parseErr)
	}
	err := PayloadParseError(parseErr, len(payload))
	if strings.Contains(err.Error(), "secret-marker-81") {
		t.Fatalf("the description quotes the payload: %s", err)
	}
	if !strings.HasSuffix(err.Error(), ", 35 bytes") {
		t.Errorf("the description does not give the payload length: %s", err)
	}
	if errors.Unwrap(err) != nil || errors.Is(err, parseErr) {
		t.Errorf("the description wraps the parser error, which quotes the payload")
	}
}

// TestNewPayloadUnmarshalErrorQuotesNoPayload: the error for a provider response
// that failed to parse quotes no payload in its message or in the wrapped error the
// caller receives as its "error" field, and the shared unary path returns it.
func TestNewPayloadUnmarshalErrorQuotesNoPayload(t *testing.T) {
	payload := []byte(`{"choices": secret-marker-82 not json`)
	var v map[string]any
	parseErr := sonic.Unmarshal(payload, &v)
	bifrostErr := NewPayloadUnmarshalError(parseErr, len(payload))
	wire, err := json.Marshal(bifrostErr.Error)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	if strings.Contains(string(wire), "secret-marker-82") {
		t.Fatalf("the error sent to the caller quotes the payload: %s", wire)
	}
	if NewPayloadUnmarshalError(nil, 3).Error.Error != nil {
		t.Error("a nil parser error must wrap nothing")
	}
	var out map[string]any
	_, _, handled := HandleProviderResponse(payload, &out, nil, false, false)
	if handled == nil {
		t.Fatal("an unreadable response was accepted")
	}
	if wire, _ := json.Marshal(handled.Error); strings.Contains(string(wire), "secret-marker-82") {
		t.Fatalf("the shared unary path quotes the payload: %s", wire)
	}
	raw := NewPayloadRawResponseUnmarshalError(parseErr, len(payload))
	if raw.Error.Message != schemas.ErrProviderRawResponseUnmarshal {
		t.Errorf("raw response parse message = %q, want %q", raw.Error.Message, schemas.ErrProviderRawResponseUnmarshal)
	}
	if wire, _ := json.Marshal(raw.Error); strings.Contains(string(wire), "secret-marker-82") {
		t.Fatalf("the raw response parse error quotes the payload: %s", wire)
	}
	if NewPayloadRawResponseUnmarshalError(nil, 3).Error.Error != nil {
		t.Error("a nil raw response parser error must wrap nothing")
	}
}

var (
	rawUnmarshalReturn = regexp.MustCompile(`NewBifrostOperationError\(schemas\.(?:ErrProviderResponseUnmarshal|ErrProviderRawResponseUnmarshal|ErrProviderRawRequestUnmarshal), *([A-Za-z_][\w.]*)\)`)
	parseErrorLog      = regexp.MustCompile(`logger\.(?:Warn|Error|Debug|Info)\("([^"]*)", *([A-Za-z_][\w.]*)\)`)
	parseWords         = regexp.MustCompile(`(?i)pars|unmarshal|decod`)
)

// parseLogAllowed lists log lines whose argument is not a parser error over payload
// bytes, with the reason.
var parseLogAllowed = map[string]string{
	"gemini/gemini.go:err:Failed to decode base64 audio data: %v":                          "a base64 error names only a byte offset",
	"minimax/minimax.go:bifrostErr.Error.Message:Failed to parse minimax stream chunk: %v": "a fixed message, not the parser error",
	"bedrock/bedrock.go:err:Error decoding EventStream message: %v":                        "an EventStream framing error (length, checksum) quotes no payload bytes",
}

// TestProviderPayloadParseErrorsGoThroughPayloadParseError fails on a provider
// source line that returns or logs a parser error over provider payload bytes as it
// is: a returned ErrProviderResponseUnmarshal must use NewPayloadUnmarshalError (and
// ErrProviderRawResponseUnmarshal or ErrProviderRawRequestUnmarshal must wrap
// PayloadParseError, as NewPayloadRawResponseUnmarshalError does), and
// a log line about a failed parse must pass PayloadParseError (directly, or through a
// variable assigned from it a few lines above).
func TestProviderPayloadParseErrorsGoThroughPayloadParseError(t *testing.T) {
	root := ".."
	var problems []string
	err := filepath.WalkDir(root, func(path string, d fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if d.IsDir() || !strings.HasSuffix(path, ".go") || strings.HasSuffix(path, "_test.go") {
			return nil
		}
		data, err := os.ReadFile(path)
		if err != nil {
			return err
		}
		rel, _ := filepath.Rel(root, path)
		rel = filepath.ToSlash(rel)
		lines := strings.Split(string(data), "\n")
		for i, line := range lines {
			if m := rawUnmarshalReturn.FindStringSubmatch(line); m != nil && m[1] != "nil" {
				problems = append(problems, rel+":"+strconv.Itoa(i+1)+": returns a raw parser error; use NewPayloadUnmarshalError or NewPayloadRawResponseUnmarshalError")
			}
			m := parseErrorLog.FindStringSubmatch(line)
			if m == nil || !parseWords.MatchString(m[1]) || !strings.Contains(m[1], "%") {
				continue
			}
			if _, ok := parseLogAllowed[rel+":"+m[2]+":"+m[1]]; ok {
				continue
			}
			if assignedFromPayloadParseError(lines, i, m[2]) {
				continue
			}
			problems = append(problems, rel+":"+strconv.Itoa(i+1)+": logs a raw parser error; wrap it in PayloadParseError")
		}
		return nil
	})
	if err != nil {
		t.Fatalf("walk: %v", err)
	}
	for _, p := range problems {
		t.Error(p)
	}
}

// assignedFromPayloadParseError reports whether name was assigned from
// PayloadParseError within the ten lines above line i.
func assignedFromPayloadParseError(lines []string, i int, name string) bool {
	for j := i - 1; j >= 0 && j >= i-10; j-- {
		if strings.Contains(lines[j], name+" := providerUtils.PayloadParseError(") || strings.Contains(lines[j], name+" = providerUtils.PayloadParseError(") ||
			strings.Contains(lines[j], name+" := PayloadParseError(") {
			return true
		}
	}
	return false
}
