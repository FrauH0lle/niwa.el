package main

import (
	"strings"
	"unicode"
	"unicode/utf8"
)

// Match GitLab's namespace components without accepting a prefix of a bad path.
func gitlabMentionHandle(text string) (int, bool) {
	end := 0
	for end < len(text) {
		c := text[end]
		if c != '-' && c != '_' && c != '.' && c != '/' && (c < '0' || c > '9') && (c < 'A' || c > 'Z') && (c < 'a' || c > 'z') {
			break
		}
		end++
	}
	next, _ := utf8.DecodeRuneInString(text[end:])
	if unicode.IsLetter(next) || unicode.IsNumber(next) {
		return end, false
	}
	path := strings.TrimRight(text[:end], ".")
	depth := 0
	for part := range strings.SplitSeq(path, "/") {
		depth++
		if len(part) == 0 || len(part) > 255 || depth > 21 || part[0] == '-' || part[len(part)-1] == '.' ||
			strings.HasSuffix(part, ".git") || strings.HasSuffix(part, ".atom") {
			return end, false
		}
	}
	return len(path), true
}

type gitlabMentionBlocks struct {
	githubMentionBlocks
	quoteFence int
}

func (b *gitlabMentionBlocks) skip(line string, proseOpen bool) bool {
	trim := strings.TrimLeft(line, " ")
	rest := strings.TrimLeft(trim, ">")
	width := len(trim) - len(rest)
	if b.fence == "" && width >= 3 && len(line)-len(trim) < 4 && strings.Trim(rest, " \t\r\n") == "" {
		if b.quoteFence == 0 {
			b.quoteFence = width
		} else if width >= b.quoteFence {
			b.quoteFence = 0
		}
		b.quoted = false
		return true
	}
	return b.quoteFence != 0 || b.githubMentionBlocks.skip(line, proseOpen)
}
