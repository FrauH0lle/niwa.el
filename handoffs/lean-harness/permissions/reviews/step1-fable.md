# Fable (Claude sub-agent): critique of walkthrough step 1

Written before any reviewer had read the `workspace-super-agent/integration`
branch. The draft assumed the Inbox delivers items to the workspace chat; on
the branch it does not (start rules bind a thread to a task session
directly). Points 1–3 therefore target a design the project does not have.

## Critique of step 1 ("the trigger arrives")

The principle is right: authority comes from the principal, and the trigger only selects. The draft's handling doesn't fully follow it, in six places.

**1. The coordinator's blast radius is understated.** "Worst case: it starts an allowed job" ignores two things.
- **Selection is authority.** If orders differ in power, an injected item steers the model to the strongest one. Let deterministic rules map (source, repo, label, sender) to the eligible order and profile. The model then only decides whether the item fits, and extracts parameters.
- **The item text becomes the job's prompt.** The injection is not stopped here, only forwarded. The order's own text must be the instruction, with the item attached as quoted data. The job's profile has to be safe on the assumption that the item is hostile.

This answers open question 1: use both, with rules deciding power and the model deciding relevance.

**2. An always-on conversation is the wrong shape for a router.** This may be the "strange" feeling. A long-lived chat accumulates every untrusted item, so an injection in item 3 can still steer item 50, and content from one sender can leak into another's job or notification. Route each item in a fresh, stateless call. Persistent state should be structured records (item id, order, job id, status), not transcript.

**3. Notifications are an attack surface.** "Notify the owner" is not harmless: the owner can be phished with injected text such as "reply YES to approve". Use templated notifications with the item quoted as data, and accept approvals only on the authenticated channel. Rate-limit and digest them, or a flood of parked items becomes a DoS on the owner's attention.

**4. The filter needs more than the draft lists.**
- **Edits after matching.** The label `bug` is a good signal because only people with triage rights can set it, but the body and comments can be edited afterwards by anyone. Pin the revision that was matched, and check author association through the API, never from text.
- **Self-triggering.** The agent's own PRs, comments and mails produce webhooks. Filter out its own actor.
- **Schedule ticks.** These are owner-authored and carry no content, so they are not third-party items. The table shouldn't lump them in.

**5. The laptop column is too clean.** "Nothing to check" holds at this step. But the real axis is attended versus unattended and trusted versus untrusted content, not laptop versus server. A laptop prompt saying "fix the issue at this URL" pulls in third-party text one step later. A laptop session left running overnight is the server case. I would label the columns "principal present" and "principal absent", so later steps don't hard-code the machine.

**6. "Never improvise" is right for actions and too strict for thinking** (open question 3). Add a zero-power default order, triage: summarise the item, classify it, and propose "run order P on this" to the owner. The owner's one-click confirmation is then also the low-friction ad-hoc mechanism for open question 2.

**Ad-hoc orders (open question 2).** Use channels where the platform does the authentication:
- a session on the server's own Emacs, or over SSH;
- a private chat channel;
- a `/niwa …` comment from a collaborator account, verified through the API.

Don't accept orders by email. At most, let email produce a proposal that is confirmed elsewhere.

**Missing from the step.** The output of step 1 should be a fixed record: (order id, profile id, pinned item revision, budget). Everything downstream should derive from that record, not from the coordinator's prose.
