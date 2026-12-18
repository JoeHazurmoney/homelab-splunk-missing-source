# Why more data didn't mean more answers

A 16-slide briefing on long context and long AI runs. It starts with a question: why did pointing
an LLM at a very large data set give thin answers? It then covers what the research says about
long context, what the frontier labs recommend, and how to keep one agent on track for hours or
days with a written spec and `/goal`.

This deck is general. It is not about Splunk. It uses Joe's software supply chain build as its
worked example.

## What is here

- **The source** is in `project/`, laid out like [the adoption deck](../adoption/deck/README.md).
  `project/deck.json` lists the slides in order. `project/deck.css` holds the shared look.
  `project/slides/` has one HTML file per slide. Each slide's speaker notes are in its `<aside>`.
- **No PowerPoint or PDF yet.** The adoption deck keeps both exports next to its source. Export
  these from the Slides artifact and add them here.
- **Fonts** (Space Grotesk, Inter, JetBrains Mono) load from Google Fonts, as listed in
  `project/deck.json`.

## The story

| Part | Slides |
|---|---|
| The puzzle | Cover, and the question a colleague raised. |
| What the research says | The window is not the whole story; context is a budget. |
| What the labs recommend | Clear and compact, write it down, load just in time, split the work. |
| A worked example | The files that carry memory between sessions: rules, handoff note, decision records, skills. |
| Long runs | Why they drift, spec-driven development, a real spec, and a real `/goal`. |
| Questions to ask | What to bring to the analysis. |

## Keeping it true

The numbers on the slides come from vendor and research sources, named on each slide. They are
vendor tests, so read them as direction, not guarantees. The `/goal` and spec claims were checked
against Anthropic's `/goal` docs and OpenAI's Codex cookbook on 2026-12-17.
