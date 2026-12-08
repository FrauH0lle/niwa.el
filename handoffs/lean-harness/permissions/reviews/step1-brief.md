# Walkthrough, step 1: the trigger arrives

The maintainer found the result of the last round (B plus additions) "feels
strange" but can't say why. We now step through both processes in parallel,
greenfield (ignore what niwa or other harnesses do today), asking at each step
"what is a good way to handle the situation here?". This is step 1. Please
critique it: what is wrong, what is missing, what would you do differently.
Under ~500 words, concrete.

- **Laptop:** the user types a prompt into a session.
- **Server:** the inbox delivers an item (email, issue, webhook, schedule
  tick) to the workspace chat, the always-on coordinator conversation that
  decides what to do with it.

## Draft analysis

| Question | Laptop | Server |
|---|---|---|
| Who speaks? | The principal (the user). | Usually a third party; sometimes the owner, but the channel may not prove it (email From can be spoofed). |
| Where does authority come from? | The prompt itself. | Not from the item. From standing orders the owner wrote beforehand ("for issues labelled `bug` in repo X, prepare a fix"). The item only selects among them. |
| What is the item? | An instruction. Pasted content inside it is the user's choice. | Data. Its text may contain instructions; they carry no authority. |
| What decides what happens? | The user, by writing the prompt. | Matching the item against standing orders. |
| What can go wrong here? | Little; the user may be unaware the prompt implies boundary crossings (e.g. "install pandas" needs network). | Injection steering the coordinator; spoofed owner mail; floods (cost DoS); an item no order covers, where the agent improvises. |

## Draft handling

**Laptop:** nothing to check. The session already has its settings (from
user/project defaults); the prompt does not change them. Boundary crossings it
implies are handled later, when they happen.

**Server:**

1. A deterministic filter first: source, sender, repo, label, rate limit per
   source, dedup. No model involved. Items failing it are parked.
2. The coordinator (an LLM) reads the item and picks one standing order, or
   none. Its own powers are tiny: read the inbox, start a session from a
   predefined profile, notify the owner. No Bash, no file writes, no
   credentials. Worst case under injection: it starts an allowed job or sends
   the owner a notification.
3. No matching order: park the item and notify the owner. Never improvise.
4. Owner-authored ad-hoc orders only via an authenticated channel (e.g. a
   channel only the owner can post in, or signed messages), never via plain
   email.

## Emerging principle

Authority comes from the principal, never from the trigger's content. On the
laptop the principal is present and is the trigger. On the server the
principal is absent, so authority must be delegated in advance (standing
orders + profiles) and the trigger can only select among them.

## Open questions for this step

- Should routing be deterministic rules, an LLM, or both (rules narrow, LLM
  picks within)?
- How does the owner give ad-hoc orders to the server agent securely, and with
  low friction?
- Is "never improvise on unmatched items" too strict for an always-on agent
  that should be helpful?
