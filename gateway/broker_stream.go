package main

import (
	"bufio"
	"bytes"
	"encoding/json"
	"io"
	"mime"
	"net/http"
	"time"
)

const maxModelEvent = 1 << 20

type usageReport struct {
	Input         *int64 `json:"input_tokens"`
	CacheCreation *int64 `json:"cache_creation_input_tokens"`
	CacheRead     *int64 `json:"cache_read_input_tokens"`
	Output        *int64 `json:"output_tokens"`
	InputDetails  struct {
		Cached int64 `json:"cached_tokens"`
	} `json:"input_tokens_details"`
}

func (r usageReport) update(u *modelUsage) bool {
	for _, count := range []struct{ reported, total *int64 }{
		{r.Input, &u.Input}, {r.CacheCreation, &u.CacheCreation}, {r.CacheRead, &u.CacheRead}, {r.Output, &u.Output},
	} {
		if count.reported != nil {
			if *count.reported < 0 || *count.reported > maxTokenCount {
				return false
			}
			*count.total = max(*count.total, *count.reported)
		}
	}
	return true
}

func (r usageReport) responses(u *modelUsage) bool {
	cached := r.InputDetails.Cached
	if r.Input == nil || r.Output == nil || *r.Input > maxTokenCount || cached < 0 || cached > *r.Input {
		return false
	}
	*u = modelUsage{Input: *r.Input - cached, CacheRead: cached, Output: *r.Output}
	return u.valid()
}

func (b *broker) reply(w http.ResponseWriter, resp *http.Response, finish func(*modelUsage) bool, responses bool) {
	media, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	switch media {
	case "text/event-stream":
		b.stream(w, resp.Body, finish, responses)
	case "application/json":
		body, err := io.ReadAll(io.LimitReader(resp.Body, modelBodyMax+1))
		var message struct{ Usage usageReport }
		var usage modelUsage
		if err == nil && len(body) <= modelBodyMax && !b.containsModelKey(body) && json.Unmarshal(body, &message) == nil &&
			((responses && message.Usage.responses(&usage)) ||
				(!responses && message.Usage.Input != nil && message.Usage.Output != nil && message.Usage.update(&usage))) {
			if finish(&usage) {
				w.Header().Set("Content-Type", "application/json")
				w.Write(body)
				return
			}
			modelError(w, 403, usageUnknown, "could not record model usage")
			return
		}
		fallthrough
	default:
		finish(nil)
		modelError(w, 502, "api_error", "invalid upstream model response")
	}
}

func (b *broker) stream(w http.ResponseWriter, body io.Reader, finish func(*modelUsage) bool, responses bool) {
	r := bufio.NewReaderSize(body, maxModelEvent)
	controller := http.NewResponseController(w)
	defer controller.SetWriteDeadline(time.Time{})
	var frame, data []byte
	var usage modelUsage
	var started, output, sent bool
	var name string
	for {
		line, err := r.ReadSlice('\n')
		if err != nil || len(frame)+len(line) > maxModelEvent {
			break
		}
		frame = append(frame, line...)
		line = bytes.TrimRight(line, "\r\n")
		if value, ok := bytes.CutPrefix(line, []byte("data:")); ok {
			data = append(data, bytes.TrimPrefix(value, []byte(" "))...)
			data = append(data, '\n')
		}
		if responses {
			if value, ok := bytes.CutPrefix(line, []byte("event:")); ok {
				name = string(bytes.TrimPrefix(value, []byte(" ")))
			}
		}
		if len(line) != 0 {
			continue
		}
		if b.containsModelKey(frame) {
			break
		}
		var event struct {
			Type     string
			Message  struct{ Usage usageReport }
			Response struct{ Usage usageReport }
			Usage    usageReport
		}
		if len(data) != 0 && json.Unmarshal(data, &event) != nil {
			break
		}
		valid, terminal := true, false
		switch {
		case responses && name != "" && name != event.Type:
			valid = false
		case responses && (event.Type == "response.completed" || event.Type == "response.incomplete"):
			valid, terminal = event.Response.Usage.responses(&usage), true
		case event.Type == "error" || responses && event.Type == "response.failed":
			valid = false
		case !responses && event.Type == "message_start":
			valid = !started && event.Message.Usage.Input != nil && event.Message.Usage.update(&usage)
			started = valid
		case !responses && event.Type == "message_delta":
			valid = started && event.Usage.update(&usage)
			output = output || event.Usage.Output != nil
		case !responses && event.Type == "message_stop":
			valid, terminal = started && output, true
		}
		if !valid {
			break
		}
		// Clients may settle immediately after the terminal event; publish usage first.
		if terminal && !finish(&usage) {
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		controller.SetWriteDeadline(time.Now().Add(30 * time.Second))
		if _, err := w.Write(frame); err != nil || controller.Flush() != nil || terminal {
			return
		}
		sent = true
		frame, data, name = frame[:0], data[:0], ""
	}
	finish(nil)
	if !sent {
		modelError(w, 502, "api_error", "invalid upstream model stream")
	}
}
