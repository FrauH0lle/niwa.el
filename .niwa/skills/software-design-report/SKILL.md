---
name: software-design-report
description: Generates concise, non-repetitive HTML and print-ready PDF software design documents (SDDs / RFCs) with question-driven architecture narratives, clean diagrams, and bullet-summarized figures. Use when documenting software components, system designs, or technical architecture.
---

# Software Component & System Design Report

## 1. Anti-Repetition Rule (DRY Principle)
- **State every fact once.** Do not restate the problem statement in the conclusion, and never narrate data already shown in a table or diagram.
- **No filler transitions.** Cut phrases like *"As mentioned above," "In order to,"* or *"It is important to note that."*
- **Paragraph cap:** Maximum 2–3 lines per paragraph. Use structured bullets or comparison tables for anything longer.

## 2. Narrative Structure (Question-Driven)
Organize the document to tell a clear engineering story rather than stacking disconnected choices:
1. **Design Goal & Scope (3–5 bullets):** What component are we building, what problem does it solve, and what is explicitly **out of scope**?
2. **Core Questions to Answer:** List the 2–4 critical engineering questions this design must resolve (e.g., *How do we handle burst writes without dropping events?*).
3. **Architecture & Data Flow:** One high-level component/sequence diagram followed by 3–4 bullets explaining the happy path and failure boundary.
4. **Design Decisions (Story Format):** Group decisions by the **Core Question** they answer. For each question, use a compact **Options vs. Trade-offs table** followed by one bold **Decision** line explaining *why* it wins under our constraints.
5. **Key Figures & Benchmarks:** Clean charts/tables paired with 2–3 takeaway bullets.
6. **Open Risks & Next Steps:** Table of unresolved edge cases, owners, and target milestones.

## 3. Clean Figures & Plots Rules
- **Let the plot speak:** Keep labels short (1–3 words max, e.g., `Write Latency (ms)`, `Service A`). Remove redundant subtitles, grid clutter, and legends when direct line/bar labels fit.
- **Bullet summary only:** Every figure or diagram gets a bold 1-line title (stating the insight, e.g., *Figure 1: Async batching cuts P99 latency by 62%*) plus **2–3 concise bullets** highlighting the takeaway. Never write prose blocks under figures.
- **Embed clean SVG/Mermaid:** Generate crisp inline SVGs for architecture diagrams and plots so they scale sharply in both HTML and PDF.

## 4. Visual & Print Layout (HTML/PDF)
- **Page & Typography:** A4 (`margin: 16mm`), clean sans-serif (`Inter`, `10pt`, `line-height: 1.45`), monospace (`JetBrains Mono`, `8.5pt`) for interfaces, payloads, and metrics.
- **Visual Anchors:** Use subtle callout cards (`#F8FAFC` background, `3px` left border) for the **Core Questions** and **Final Decisions** so a reader can scan the entire story in 60 seconds.
- **Page Break Protection:** Apply `break-inside: avoid` on figures, decision cards, code snippets, and table rows; `break-after: avoid` on headings.

## 5. Pre-Output Self-Audit
Before finalizing the HTML/PDF:
1. Delete any sentence that repeats information found in a table, figure, or earlier section.
2. Check every chart/diagram label—shorten anything longer than 3 words.
3. Verify that every design decision directly answers one of the **Core Questions** from Section 2.
