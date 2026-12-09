# The assistant as a voice over an agent (GPT-Live), a design

Status: proposed, not built. The current assistant keeps working as it does; this would be a new voice provider beside
Gemini Live and OpenAI Realtime.

## Why

Today one live voice model does everything. It talks, looks at pictures of the page, decides what to do and calls the
app's tools itself: `show_math`, `write_text`, `write_math`, the drawing tools, `plot_graph`, `lean_check`, `think_hard`
and `prove_in_lean`. Testing the Lean work showed where that breaks:

- The voice model is fast but shallow. It guessed Lean names, gave up after one try, and spoke proofs from memory even
  when told not to.
- Whether work is handed on is the voice model's choice. "Help me understand the proof that…" read to it as a request
  for an explanation, so it never called the prover.
- The app can refuse a tool call, but it can't stop speech. The voice is generated on the provider's servers.

The fix that worked for the prover was the harness: a stronger model in a loop with tools, progress the user can see, and
the app deciding when work starts. This design applies that to the whole assistant. A voice model holds the
conversation. One agent does the work. The app (the conductor) decides what work happens.

The per-turn steering now in the OpenAI Realtime path is the interim form of the conductor. It reads each turn before the
model answers and hands proof requests to the prover itself.

## What GPT-Live provides

From OpenAI's guides ([Getting started](https://developers.openai.com/api/docs/guides/live),
[Delegation and tools](https://developers.openai.com/api/docs/guides/live-delegation),
[Managing sessions](https://developers.openai.com/api/docs/guides/live-conversations),
[WebSockets](https://developers.openai.com/api/docs/guides/voice-websockets?api=live)):

- A full-duplex voice model, `gpt-live-1.1`, over `wss://api.openai.com/v1/live/sessions`, authorised with the user's
  API key. The first message is `session.start` with the model, instructions (at most 16,384 tokens), the audio format
  (16-bit PCM at 24 or 16 kHz, mono), the voice and `delegation: {"type": "client"}`. Audio goes up as
  `session.input_audio.append` and comes down as `session.output_audio.delta`. Transcripts of both sides arrive as
  `session.input_transcript.delta` and `session.output_transcript.delta`, with session-timeline times.
- **Client delegation.** When the model decides something needs doing, the app receives `session.delegation.created`
  with an id and nothing else. The voice keeps talking meanwhile. The app sends results back as text of at most 500
  tokens: `session.commentary.append` for what the voice should say, `session.thinking.append` for what it should know
  but not say yet. `session.instructions.append` gives a trusted direction for the whole session and can interrupt speech.

What it doesn't provide, which shapes everything below:

- **No pictures.** The voice can't see the page.
- **No tools in client mode.** The voice can't call `show_math` or anything else.
- **No task in a delegation.** The app works out what was asked from the transcript.
- **No app-started delegation** is documented. The voice decides when to delegate.

## Architecture

```mermaid
flowchart LR
    subgraph Device["iPad: Manicule"]
        Mic["Microphone and speaker<br/>(TutorAudio)"]
        Live["GPT-Live client<br/>(WebSocket)"]
        Turns["Turn tracker<br/>transcript deltas → turns"]
        Conductor["Conductor<br/>decides what work starts,<br/>routes answers, cancels"]
        Agent["Agent loop<br/>Responses API model + tools"]
        Page["Page and panel<br/>(marks, show maths, plots,<br/>proof cards, progress)"]
        Watcher["Page watcher<br/>describes what changed"]
    end
    subgraph OpenAI
        GPTLive["gpt-live-1.1<br/>(voice)"]
        Responses["Responses API<br/>(reasoning model)"]
    end
    subgraph AWS["User's AWS account"]
        Lean["manicule-cloud<br/>Lean + Mathlib"]
    end

    Mic <-->|"PCM audio"| Live
    Live <-->|"session events"| GPTLive
    Live -->|"transcripts"| Turns
    Turns -->|"each user turn"| Conductor
    Live -->|"delegation.created (id)"| Conductor
    Conductor -->|"task: turn + context + picture"| Agent
    Agent <-->|"tool loop"| Responses
    Agent -->|"lean_check, search_mathlib<br/>(SigV4)"| Lean
    Agent -->|"marks, maths, plots, proofs"| Page
    Agent -->|"progress, results, questions"| Conductor
    Conductor -->|"commentary / thinking /<br/>instructions.append"| Live
    Watcher -->|"page description"| Conductor
    Page --> Watcher
```

### The parts

**GPT-Live client.** A third `LiveVoiceClient` beside `GeminiLiveClient` and `OpenAIRealtimeClient`. It starts the
session, streams the microphone, plays the voice, and turns server events into app events. It has no tools to declare.

**Turn tracker.** Builds whole turns from transcript fragments, using their times, so the app always knows what the
user last said and what the voice last said. A delegation carries no task, so this is how the app knows what was asked.

**Conductor.** The harness, and the one place that decides what work runs. It:

- answers a delegation by building the task (the user's last turn, the recent conversation, the current picture of the
  page) and starting the agent;
- reads every user turn itself and starts work the voice didn't ask for, such as a proof request. It then tells the
  voice with `session.instructions.append`, "the app is working on this; give only the idea". This covers the missing
  app-started delegation, and the failure where the voice spoke a proof instead of delegating;
- routes an answer to the agent that asked the question;
- cancels work when the user says stop or changes the subject, since the voice can't cancel anything;
- runs one task at a time per notebook. Later requests queue, or join the running task when they refine it.

**Agent.** One reasoning model in a loop on the Responses API, as the prover is now, holding every tool the voice holds
today:

| Today (voice model) | In this design (agent) |
| --- | --- |
| `look_at_page`, boxed area | `look_at_page`: takes the picture itself, at the size it needs |
| `show_math` | `show_math`, into the panel |
| `write_text`, `write_math`, drawing tools, `point_at`, `erase_mark`, `clear_marks` | the same, on the page's red layer |
| `plot_graph`, `draw_figure` | the same |
| `lean_check`, `prove_in_lean` | `lean_check`, `search_mathlib`, and the prover as a sub-loop |
| `think_hard` | not needed: the agent is the stronger model |
| (none) | `show_progress`, `ask_user`, `say` (a result for the voice) |

It writes to the page and the panel directly, so results don't pass through the voice at all. It reports to the voice
only what to say: a sentence or two through `commentary.append`, never the proof itself.

**Page watcher.** The voice can't see. When the page changes, or the user starts talking, the watcher has a cheap model
describe what is on screen in a few lines, and sends that as `thinking.append`. That gives the voice enough to talk
about ("the integral you just wrote") without seeing it.

## How a turn goes

1. **Talk.** The user says something conversational. GPT-Live answers on its own, and nothing else happens.
2. **Delegated work.** The user asks "what's the integral of x cos x from 0 to 1?". GPT-Live acknowledges ("let me work
   that out") and delegates. The conductor builds the task from the turn tracker and a picture, and the agent solves it,
   checks the result, and shows it with `show_math`. The conductor sends "the answer, sin 1 + cos 1 − 1, is in the panel"
   as commentary, and the voice says it.
3. **Work the app starts.** The user says "help me understand the proof that probability is continuous". The conductor
   sees a proof request before the voice answers, starts the agent with the prover, and sends an instruction: give the
   idea only. The voice says the idea and that the checked proof is coming. The agent's progress shows in the panel, and
   key points go to the voice as thinking. When Lean accepts the proof, the outline card appears and the conductor sends
   "it's proved; offer to go through it".
4. **A question.** The agent needs a decision ("by contradiction, or by the rational root theorem?"). The conductor sends
   it as commentary and the voice asks. The user's next turn goes to the waiting agent as the answer, and the work carries
   on.
5. **Walking through.** The user says "go through it". The conductor gives the voice the proof one step at a time, as
   commentary, and waits for "next" between steps.

## Costs and speed

- GPT-Live bills by session time (reported at about $0.05 a minute; check OpenAI's pricing page). The agent bills by
  tokens on the Responses API, and only while it works.
- The voice answers at once. Agent work takes seconds for a calculation and a minute or more for a proof, with progress
  in the panel throughout.

## Keys and privacy

As now, the user's own OpenAI key stays in the keychain and the app connects straight to OpenAI. OpenAI's WebSocket guide
recommends keeping keys on a server and using WebRTC on mobile. That suits a hosted product. For a bring-your-own-key
app the risk is the same as the current Realtime path. The Lean server stays in the user's AWS account, reached with
SigV4.

## Risks and open questions

- Whether page descriptions are enough for natural talk about handwriting, without the voice seeing the page.
- The voice still decides delegation for everything the conductor doesn't recognise. The conductor's rules need tuning
  from real sessions.
- Commentary is capped at 500 tokens and paraphrased by the voice, so anything exact belongs in the panel.
- Long sessions: past 90% of the 128k context, GPT-Live starts a fresh engine with the instructions and up to 8,192
  tokens of history. The conductor should keep its own summary to resend.
- Gaps in what was read: parts of two guides came through as summaries, and the prompting guide wasn't read.
- Gemini Live has no client delegation. That provider keeps today's design.

## Plan

1. GPT-Live client and turn tracker, behind a voice provider setting. Voice only: no tools, no delegation.
2. Conductor and agent with `look_at_page` and `show_math`, and the delegation round trip.
3. Move the page tools (writing, drawing, plots, figures) to the agent.
4. The prover as an agent tool; work the app starts; questions; walking through a proof.
5. The page watcher.
6. Retire the per-turn steering for this provider.
