package main

import (
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
)

var backtickRun = regexp.MustCompile("`+")

// shortcut: recognize simple Markdown blocks and code spans, not nested list
// containers or raw HTML; use a Markdown parser when full GFM is required.
func commentMentions(body string) ([]string, bool) {
	var mentions []string
	seen := make(map[string]bool)
	add := func(text string) bool {
		for i := 0; i < len(text); i++ {
			if text[i] != '@' || escapedAt(text, i) {
				continue
			}
			prev, _ := utf8.DecodeLastRuneInString(text[:i])
			if prev == '_' || prev == '@' || unicode.IsLetter(prev) || unicode.IsNumber(prev) {
				continue
			}
			end := i + 1
			for end < len(text) {
				c := text[end]
				if c != '-' && (c < '0' || c > '9') && (c < 'A' || c > 'Z') && (c < 'a' || c > 'z') {
					break
				}
				end++
			}
			if name := text[i+1 : end]; len(name) > 0 && len(name) <= 39 && name[0] != '-' && name[len(name)-1] != '-' {
				next, _ := utf8.DecodeRuneInString(text[end:])
				if next != '/' && next != '_' && !unicode.IsLetter(next) && !unicode.IsNumber(next) {
					handle := text[i:end]
					if !seen[handle] {
						if len(mentions) == maxEntryItems {
							return true
						}
						seen[handle] = true
						mentions = append(mentions, handle)
					}
				}
			}
			i = end - 1
		}
		return false
	}
	start, end := 0, 0
	var fence string
	quoted := false
	for line := range strings.SplitAfterSeq(body, "\n") {
		offset := end
		end += len(line)
		trim := strings.TrimLeft(line, " ")
		indented := len(line)-len(trim) >= 4 || strings.HasPrefix(trim, "\t")
		blank := strings.TrimSpace(trim) == ""
		var run string
		if !indented && (strings.HasPrefix(trim, "```") || strings.HasPrefix(trim, "~~~")) {
			run = trim[:len(trim)-len(strings.TrimLeft(trim, trim[:1]))]
		}
		skip := true
		switch {
		case fence != "":
			if strings.HasPrefix(run, fence) && strings.TrimSpace(trim[len(run):]) == "" {
				fence = ""
			}
		case run != "" && (run[0] == '~' || !strings.Contains(trim[len(run):], "`")):
			fence, quoted = run, false
		case !indented && strings.HasPrefix(trim, ">"):
			quoted = strings.Trim(trim, "> \t\r\n") != ""
		case blank:
			quoted = false
		case (!indented || start < offset) && (!quoted || strings.HasPrefix(trim, "# ")):
			quoted, skip = false, false
		}
		if skip {
			if proseMentions(body[start:offset], add) {
				return mentions, true
			}
			start = end
		}
	}
	return mentions, proseMentions(body[start:], add)
}

func escapedAt(text string, i int) bool {
	j := i
	for j > 0 && text[j-1] == '\\' {
		j--
	}
	return (i-j)%2 != 0
}

func proseMentions(text string, add func(string) bool) bool {
	runs := backtickRun.FindAllStringIndex(text, -1)
	next := make(map[int]int)
	closing := make([]int, len(runs))
	for i := len(runs) - 1; i >= 0; i-- {
		n := runs[i][1] - runs[i][0]
		closing[i] = next[n]
		next[n] = i
	}
	start := 0
	for i := 0; i < len(runs); i++ {
		open := runs[i][0]
		if end := closing[i]; end > i && !escapedAt(text, open) {
			if add(text[start:open]) {
				return true
			}
			start, i = runs[end][1], end
		}
	}
	return add(text[start:])
}
