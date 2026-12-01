package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"strings"
)

type brokerObject map[string]json.RawMessage

func (o *brokerObject) UnmarshalJSON(data []byte) error {
	invalid := errors.New("invalid broker object")
	d := json.NewDecoder(bytes.NewReader(data))
	if start, err := d.Token(); err != nil || start != json.Delim('{') {
		return invalid
	}
	fields := make(brokerObject)
	for d.More() {
		token, err := d.Token()
		key, ok := token.(string)
		var value json.RawMessage
		if err != nil || !ok || fields[key] != nil || d.Decode(&value) != nil {
			return invalid
		}
		fields[key] = value
	}
	if end, err := d.Token(); err != nil || end != json.Delim('}') || d.Decode(new(any)) != io.EOF {
		return invalid
	}
	*o = fields
	return nil
}

func (o brokerObject) text(key string) string {
	var text string
	json.Unmarshal(o[key], &text)
	return text
}

func modelRequest(body []byte, responses bool) (string, int64, bool) {
	var fields brokerObject
	if json.Unmarshal(body, &fields) != nil {
		return "", 0, false
	}
	if responses {
		return responsesRequest(fields, len(body))
	}
	for key := range fields {
		switch key {
		case "model", "max_tokens", "messages", "system", "tools", "stream",
			"temperature", "top_p", "top_k", "stop_sequences", "metadata", "thinking",
			"tool_choice", "cache_control", "service_tier", "context_management", "output_config", "output_format", "speed":
		default:
			return "", 0, false
		}
	}
	model := fields.text("model")
	var maxTokens int64
	var messages, tools []brokerObject
	if model == "" || json.Unmarshal(fields["max_tokens"], &maxTokens) != nil || maxTokens <= 0 || maxTokens > maxTokenCount ||
		json.Unmarshal(fields["messages"], &messages) != nil || len(messages) == 0 ||
		fields["tools"] != nil && json.Unmarshal(fields["tools"], &tools) != nil {
		return "", 0, false
	}
	for _, tool := range tools {
		if tool["type"] != nil && tool.text("type") != "custom" {
			return "", 0, false
		}
	}
	images, ok := modelContent(fields["system"], false)
	if !ok {
		return "", 0, false
	}
	for _, message := range messages {
		n, ok := modelContent(message["content"], true)
		if !ok {
			return "", 0, false
		}
		images += n
	}
	return model, modelReservation(len(body), images, maxTokens), true
}

func modelReservation(size int, images, maxTokens int64) int64 {
	// shortcut: estimate inline input plus framing and image padding; revisit with measured usage.
	return (int64(size)+1024+images*16384)*25 + maxTokens*20
}

func responsesRequest(fields brokerObject, size int) (string, int64, bool) {
	for key := range fields {
		switch key {
		case "model", "max_output_tokens", "input", "instructions", "store", "stream", "tools", "tool_choice",
			"temperature", "top_p", "reasoning", "text", "parallel_tool_calls", "service_tier", "prompt_cache_key":
		default:
			return "", 0, false
		}
	}
	model := fields.text("model")
	var maxTokens int64
	var tools []brokerObject
	if model == "" || !bytes.Equal(fields["store"], []byte("false")) ||
		json.Unmarshal(fields["max_output_tokens"], &maxTokens) != nil || maxTokens <= 0 || maxTokens > maxTokenCount ||
		fields["tools"] != nil && json.Unmarshal(fields["tools"], &tools) != nil {
		return "", 0, false
	}
	for _, tool := range tools {
		if tool.text("type") != "function" {
			return "", 0, false
		}
	}
	if fields["tool_choice"] != nil {
		var choice brokerObject
		switch fields.text("tool_choice") {
		case "auto", "none", "required":
		default:
			if json.Unmarshal(fields["tool_choice"], &choice) != nil || choice.text("type") != "function" {
				return "", 0, false
			}
		}
	}
	var images int64
	if fields.text("input") == "" {
		var items []brokerObject
		if json.Unmarshal(fields["input"], &items) != nil || len(items) == 0 {
			return "", 0, false
		}
		for _, item := range items {
			switch item.text("type") {
			case "function_call", "function_call_output":
				if item.text("type") == "function_call_output" && !bytes.HasPrefix(item["output"], []byte(`"`)) {
					return "", 0, false
				}
			case "", "message":
				if bytes.HasPrefix(item["content"], []byte(`"`)) {
					continue
				}
				var parts []brokerObject
				if json.Unmarshal(item["content"], &parts) != nil || len(parts) == 0 {
					return "", 0, false
				}
				for _, part := range parts {
					switch part.text("type") {
					case "input_text", "output_text", "refusal":
					case "input_image":
						u := part.text("image_url")
						if part["file_id"] != nil || !strings.HasPrefix(u, "data:image/") || !strings.Contains(u, ";base64,") {
							return "", 0, false
						}
						images++
					default:
						return "", 0, false
					}
				}
			default:
				return "", 0, false
			}
		}
	}
	return model, modelReservation(size, images, maxTokens), true
}

func modelContent(content json.RawMessage, toolResults bool) (int64, bool) {
	if len(content) == 0 || content[0] == '"' {
		return 0, true
	}
	var blocks []brokerObject
	if json.Unmarshal(content, &blocks) != nil {
		return 0, false
	}
	var images int64
	for _, block := range blocks {
		switch block.text("type") {
		case "text", "thinking", "redacted_thinking", "tool_use":
		case "image":
			var source brokerObject
			if json.Unmarshal(block["source"], &source) != nil || source.text("type") != "base64" {
				return 0, false
			}
			images++
		case "tool_result":
			if !toolResults {
				return 0, false
			}
			n, ok := modelContent(block["content"], false)
			if !ok {
				return 0, false
			}
			images += n
		default:
			return 0, false
		}
	}
	return images, true
}
