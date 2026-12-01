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

func (b *broker) reply(w http.ResponseWriter, resp *http.Response, finish func(*modelUsage) bool) {
	media, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	switch media {
	case "text/event-stream":
		b.stream(w, resp.Body, finish)
	case "application/json":
		body, err := io.ReadAll(io.LimitReader(resp.Body, modelBodyMax+1))
		var message struct{ Usage usageReport }
		var usage modelUsage
		if err == nil && len(body) <= modelBodyMax && !bytes.Contains(body, []byte(b.key)) &&
			json.Unmarshal(body, &message) == nil && message.Usage.Input != nil && message.Usage.Output != nil &&
			message.Usage.update(&usage) {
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

func (b *broker) stream(w http.ResponseWriter, body io.Reader, finish func(*modelUsage) bool) {
	r := bufio.NewReaderSize(body, maxModelEvent)
	controller := http.NewResponseController(w)
	defer controller.SetWriteDeadline(time.Time{})
	var frame, data []byte
	var usage modelUsage
	var started, output, sent bool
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
		if len(line) != 0 {
			continue
		}
		if bytes.Contains(frame, []byte(b.key)) {
			break
		}
		var event struct {
			Type    string
			Message struct{ Usage usageReport }
			Usage   usageReport
		}
		if len(data) != 0 && json.Unmarshal(data, &event) != nil {
			break
		}
		valid := true
		switch event.Type {
		case "message_start":
			valid = !started && event.Message.Usage.Input != nil && event.Message.Usage.update(&usage)
			started = valid
		case "message_delta":
			valid = started && event.Usage.update(&usage)
			output = output || event.Usage.Output != nil
		case "message_stop":
			// Clients may settle immediately after this event; publish usage first.
			if !started || !output {
				valid = false
			} else if !finish(&usage) {
				return
			}
		case "error":
			valid = false
		}
		if !valid {
			break
		}
		w.Header().Set("Content-Type", "text/event-stream")
		controller.SetWriteDeadline(time.Now().Add(30 * time.Second))
		if _, err := w.Write(frame); err != nil || controller.Flush() != nil || event.Type == "message_stop" {
			return
		}
		sent = true
		frame, data = frame[:0], data[:0]
	}
	finish(nil)
	if !sent {
		modelError(w, 502, "api_error", "invalid upstream model stream")
	}
}
