package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"time"
)

type gitlabMR struct {
	IID                            int64
	Title, Description, State, SHA string
	Author                         struct {
		ID       int64
		Username string
	}
	TargetBranch string `json:"target_branch"`
	DiffRefs     struct {
		HeadSHA string `json:"head_sha"`
	} `json:"diff_refs"`
	Diverged     *int            `json:"diverged_commits_count"`
	HeadPipeline *gitlabPipeline `json:"head_pipeline"`
}

type gitlabPipeline struct {
	ID        int64
	ProjectID int64 `json:"project_id"`
	SHA, Ref  string
	Status    string
}

func gitLabConclusion(status string) string {
	switch status {
	case "success", "skipped":
		return status
	case "failed":
		return "failure"
	case "canceled":
		return "cancelled"
	}
	return "unknown"
}

type gitlabOpenMR struct {
	Author    int64  `json:"author"`
	Head      string `json:"head,omitempty"`
	HeadFinal string `json:"head_final,omitempty"`
	Base      string `json:"base,omitempty"`
	BaseRef   string `json:"base_ref,omitempty"`
	BaseFinal string `json:"base_final,omitempty"`
	PRHash    string `json:"pr_hash"`
}

type gitlabCheckpoint struct {
	Open     map[int64]gitlabOpenMR `json:"open_merge_requests"`
	Comments *time.Time             `json:"comments,omitempty"`
	Backfill *gitlabNoteBackfill    `json:"note_backfill,omitempty"`
}

func (s *gitlabSource) Poll(ctx context.Context, repo, checkpoint string) (batch Batch, err error) {
	defer func() { batch.RateRemaining = s.rateRemaining }()
	var prior gitlabCheckpoint
	if checkpoint != "" {
		if json.Unmarshal([]byte(checkpoint), &prior) != nil || prior.Open == nil || prior.Comments != nil && prior.Comments.IsZero() {
			return Batch{}, pollStatus("invalid GitLab checkpoint")
		}
		if prior.Backfill != nil && (prior.Comments != nil || !prior.Backfill.valid()) {
			return Batch{}, pollStatus("invalid GitLab notes checkpoint")
		}
		for iid, known := range prior.Open {
			if iid <= 0 || known.Author <= 0 || !validDigest(known.PRHash) {
				return Batch{}, pollStatus("invalid GitLab checkpoint")
			}
		}
	}
	s.requestsLeft, s.bytesLeft = 1000, 128<<20
	if err := s.prepare(ctx); err != nil {
		return Batch{}, err
	}
	project := "/projects/" + url.PathEscape(repo)
	endpoint := project + "/merge_requests"
	authors := s.config.ChangeRequestAuthors[repo]
	open := make(map[int64]int64)
	for _, author := range authors {
		query := url.Values{"state": {"opened"}, "scope": {"all"}, "author_id": {strconv.FormatInt(author, 10)}}
		if err := gitLabPages(ctx, s, endpoint, query, func(page []gitlabMR, _ http.Header) error {
			for _, mr := range page {
				if mr.Author.ID != author {
					continue
				}
				if mr.IID <= 0 || mr.State != "opened" || open[mr.IID] != 0 {
					return errGitLabResponse
				}
				open[mr.IID] = author
			}
			return nil
		}); err != nil {
			return Batch{}, err
		}
	}
	var iids []int64
	for iid, known := range prior.Open {
		if open[iid] == 0 && slices.Contains(authors, known.Author) {
			open[iid] = known.Author
		}
	}
	for iid := range open {
		iids = append(iids, iid)
	}
	slices.Sort(iids)
	next := gitlabCheckpoint{Open: make(map[int64]gitlabOpenMR)}
	for _, iid := range iids {
		number := strconv.FormatInt(iid, 10)
		known := prior.Open[iid]
		var mr gitlabMR
		if _, err := s.get(ctx, endpoint+"/"+number, url.Values{"include_diverged_commits_count": {"true"}}, &mr); err != nil {
			if err == errPollNotFound {
				// GitLab's 404 proves neither closure nor deletion.
				if known.Author != 0 {
					next.Open[iid] = known
				}
				continue
			}
			return Batch{}, err
		}
		if mr.IID != iid || mr.Author.ID != open[iid] {
			return Batch{}, errGitLabResponse
		}
		kind := "pr_opened"
		switch mr.State {
		case "opened":
			if known.Author != 0 {
				kind = "pr_updated"
			}
		case "closed", "merged":
			if known.Author == 0 {
				continue
			}
			kind = "pr_closed"
		default:
			return Batch{}, errGitLabResponse
		}
		thread := repo + "/merge_requests/" + number
		ob := Observation{
			ObjectKind: "pull", ObjectID: number, Thread: s.Name() + ":" + thread,
			Kinds: []string{kind}, URL: s.config.BaseURL + "/" + repo + "/-/merge_requests/" + number,
			Author:   &Author{ID: mr.Author.ID, Login: mr.Author.Username},
			Snapshot: Snapshot{Title: mr.Title, Body: mr.Description, State: mr.State, BaseRef: mr.TargetBranch},
		}
		facts, err := s.mergeRequestFacts(ctx, project, &ob, mr, known)
		if err != nil {
			return Batch{}, err
		}
		if kind != "pr_closed" {
			next.Open[iid] = facts
		}
		batch.Observations = append(batch.Observations, ob)
	}
	comments, through, backfill, err := s.pollNotes(ctx, project, repo, prior.Comments, prior.Backfill)
	if err != nil {
		batch.PartialError = err
	}
	next.Comments, next.Backfill = through, backfill
	batch.Observations = append(batch.Observations, comments...)
	data, _ := json.Marshal(next)
	batch.Checkpoint = string(data)
	return batch, nil
}

func (s *gitlabSource) mergeRequestFacts(ctx context.Context, project string, ob *Observation, mr gitlabMR, prior gitlabOpenMR) (gitlabOpenMR, error) {
	snapshot := &ob.Snapshot
	head := mr.SHA
	if head == "" {
		head = mr.DiffRefs.HeadSHA
	}
	if head != "" && !validDigest(head) && !validGitHubSHA(head) || mr.Diverged != nil && *mr.Diverged < 0 {
		return gitlabOpenMR{}, errGitLabResponse
	}
	snapshot.HeadSHA = head
	if mr.Diverged != nil {
		behind := *mr.Diverged > 0
		snapshot.Behind, ob.Context.BehindBy = &behind, mr.Diverged
	}
	snapshot.CIConclusion = "unknown"
	if pipeline := mr.HeadPipeline; pipeline != nil {
		snapshot.CIConclusion = gitLabConclusion(pipeline.Status)
		switch pipeline.Status {
		case "created", "waiting_for_resource", "preparing", "waiting_for_callback", "pending", "running", "canceling", "manual", "scheduled":
			ob.Context.PendingChecks = []string{pipeline.Status}
		}
		if snapshot.CIConclusion == "failure" {
			jobs, err := s.failedJobs(ctx, *pipeline)
			if err != nil {
				return gitlabOpenMR{}, err
			}
			snapshot.FailingJobs = jobs
		}
	}
	if err := s.mergeBaseFacts(ctx, project, snapshot); err != nil {
		return gitlabOpenMR{}, err
	}
	next := gitlabOpenMR{Author: mr.Author.ID, Head: head, HeadFinal: snapshot.CIConclusion,
		Base: snapshot.MergeBase, BaseRef: snapshot.BaseRef, BaseFinal: snapshot.MergeBaseCI}
	// Retain the last final result for hashing only; this read may have no CI evidence.
	if head != "" && head == prior.Head && next.HeadFinal == "unknown" && prior.HeadFinal != "" {
		next.HeadFinal = prior.HeadFinal
	}
	if next.Base == prior.Base && next.BaseRef == prior.BaseRef && next.BaseFinal == "unknown" && prior.BaseFinal != "" {
		next.BaseFinal = prior.BaseFinal
	}
	otherFacts := *snapshot
	otherFacts.hashCI = &[2]string{"", next.BaseFinal}
	next.PRHash = otherFacts.changeHash()
	snapshot.hashCI = &[2]string{next.HeadFinal, next.BaseFinal}
	if snapshot.CIConclusion == "failure" && (head != prior.Head || prior.HeadFinal != "failure") && ob.Kinds[0] != "pr_closed" {
		if ob.Kinds[0] == "pr_updated" && next.PRHash == prior.PRHash {
			ob.Kinds = nil
		}
		ob.Kinds = append(ob.Kinds, "check_failed")
	}
	return next, nil
}

func (s *gitlabSource) failedJobs(ctx context.Context, pipeline gitlabPipeline) ([]string, error) {
	if pipeline.ID <= 0 || pipeline.ProjectID <= 0 {
		return nil, nil
	}
	endpoint := "/projects/" + strconv.FormatInt(pipeline.ProjectID, 10) + "/pipelines/" + strconv.FormatInt(pipeline.ID, 10) + "/jobs"
	type job struct{ Name, Status string }
	var names []string
	err := gitLabPages(ctx, s, endpoint, url.Values{"scope[]": {"failed"}}, func(page []job, _ http.Header) error {
		for _, job := range page {
			if job.Status == "failed" && job.Name != "" {
				names = append(names, job.Name)
			}
		}
		return nil
	})
	if err == errPollNotFound {
		return nil, nil
	}
	slices.Sort(names)
	return slices.Compact(names), err
}

func (s *gitlabSource) mergeBaseFacts(ctx context.Context, project string, snapshot *Snapshot) error {
	snapshot.MergeBase, snapshot.MergeBaseCI = "unknown", "unknown"
	if snapshot.HeadSHA == "" || snapshot.BaseRef == "" {
		return nil
	}
	var base struct{ ID string }
	_, err := s.get(ctx, project+"/repository/merge_base", url.Values{"refs[]": {snapshot.HeadSHA, snapshot.BaseRef}}, &base)
	if err == errPollNotFound {
		return nil
	}
	if err != nil {
		return err
	}
	if !validGitHubSHA(base.ID) && !validDigest(base.ID) {
		return errGitLabResponse
	}
	snapshot.MergeBase = base.ID
	// Only the latest pipeline on the target ref can describe this merge base.
	var pipelines []gitlabPipeline
	_, err = s.get(ctx, project+"/pipelines", url.Values{"sha": {base.ID}, "ref": {snapshot.BaseRef},
		"order_by": {"id"}, "sort": {"desc"}, "per_page": {"1"}}, &pipelines)
	if err == errPollNotFound {
		return nil
	}
	if err != nil {
		return err
	}
	if pipelines == nil {
		return errGitLabResponse
	}
	if len(pipelines) > 0 && pipelines[0].SHA == base.ID && pipelines[0].Ref == snapshot.BaseRef {
		snapshot.MergeBaseCI = gitLabConclusion(pipelines[0].Status)
	}
	return nil
}
