package main

import (
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"
)

var backtickRun = regexp.MustCompile("`+")

// handle reports the candidate length after '@', including rejected candidates.
// skipLine excludes quoted or non-prose lines and ends the current prose block.
func commentMentions(body string, handle func(string) (int, bool), skipLine func(string, bool) bool) ([]string, bool) {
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
			n, valid := handle(text[i+1:])
			end := i + 1 + n
			if valid {
				spelling := text[i:end]
				if !seen[spelling] {
					if len(mentions) == maxEntryItems {
						return true
					}
					seen[spelling] = true
					mentions = append(mentions, spelling)
				}
			}
			i = end - 1
		}
		return false
	}
	start, end := 0, 0
	for line := range strings.SplitAfterSeq(body, "\n") {
		offset := end
		end += len(line)
		if skipLine(line, start < offset) {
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
