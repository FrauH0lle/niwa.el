package main

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

func githubMentionHandle(text string) (int, bool) {
	end := 0
	for end < len(text) {
		c := text[end]
		if c != '-' && (c < '0' || c > '9') && (c < 'A' || c > 'Z') && (c < 'a' || c > 'z') {
			break
		}
		end++
	}
	if end == 0 || end > 39 || text[0] == '-' || text[end-1] == '-' {
		return end, false
	}
	next, _ := utf8.DecodeRuneInString(text[end:])
	return end, next != '/' && next != '_' && !unicode.IsLetter(next) && !unicode.IsNumber(next)
}

func githubMentionHeading(trim string) bool {
	rest := strings.TrimLeft(trim, "#")
	level := len(trim) - len(rest)
	return level >= 1 && level <= 6 && (rest == "" || rest[0] == ' ' || rest[0] == '\t')
}

type githubMentionBlocks struct {
	fence  string
	quoted bool
}

// shortcut: recognize simple Markdown blocks, not nested list containers or
// raw HTML; use a Markdown parser when full GFM is required.
func (b *githubMentionBlocks) skip(line string, proseOpen bool) bool {
	trim := strings.TrimLeft(line, " ")
	indented := len(line)-len(trim) >= 4 || strings.HasPrefix(trim, "\t")
	blank := strings.TrimSpace(trim) == ""
	var run string
	if !indented && (strings.HasPrefix(trim, "```") || strings.HasPrefix(trim, "~~~")) {
		run = trim[:len(trim)-len(strings.TrimLeft(trim, trim[:1]))]
	}
	switch {
	case b.fence != "":
		if strings.HasPrefix(run, b.fence) && strings.TrimSpace(trim[len(run):]) == "" {
			b.fence = ""
		}
	case run != "" && (run[0] == '~' || !strings.Contains(trim[len(run):], "`")):
		b.fence, b.quoted = run, false
	case !indented && strings.HasPrefix(trim, ">"):
		b.quoted = strings.Trim(trim, "> \t\r\n") != ""
	case blank:
		b.quoted = false
	case (!indented || proseOpen) && (!b.quoted || (!indented && githubMentionHeading(trim))):
		b.quoted = false
		return false
	}
	return true
}
