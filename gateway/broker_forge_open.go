package main

import (
	"context"
	"strings"
)

const forgeOpen = "pr_open"

func validForgeBase(base string) bool {
	return base != "" && len(base) <= 255 && !strings.ContainsFunc(base, func(c rune) bool { return c <= ' ' || c == 127 })
}

func (f *forgeBroker) observeOpen(ctx context.Context, o forgeOperation) string {
	pr, ok := f.adapter.branchPR(ctx, o.Repository, f.broker.config.Forge.Repositories[o.Repository].Fork, o.Branch)
	switch {
	case !ok:
		return forgeUnknown
	case pr == nil:
		if f.adapter.ref(ctx, o.Fork, o.Branch) == o.Head {
			return forgeNotDone
		}
		return forgeUnknown
	case f.openAt(*pr, o) && pr.forgeText.same(o.Approved):
		return forgeDone
	default:
		// A closed PR or different text on this branch is not ours to replace; the hold surfaces it.
		return forgeUnknown
	}
}
