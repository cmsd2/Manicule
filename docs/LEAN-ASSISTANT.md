# Checking maths in Lean: how the assistant does it

Status: built, on the `lean-checking` branch. This describes the design as it works now. `LIVE-AGENT.md` proposes where
it could go next.

## What it does

The live assistant can check maths in Lean 4 against Mathlib, on a server the user runs in their own AWS account
with manicule-cloud. Two kinds of check reach the user:

- **Quick facts.** An identity, an inequality, a calculation, or whether a known result is true. The voice model writes
  a line of Lean and calls `lean_check`. The panel says "Checked in Lean" only when Lean accepted it cleanly.
- **Proofs.** A stronger model, the prover, works the proof out in a loop with Lean: one lemma per step, then the main
  theorem built from them. The app checks the final file again itself. The proof appears as an outline card, and the
  voice walks through it a step at a time.

One rule runs through the design, from testing with real users: the user sees no proof that Lean hasn't checked. The
voice may name a strategy from memory. It may not state, show or speak a proof's steps unless they came from Lean.

## The parts

```mermaid
flowchart LR
    subgraph App["Manicule (iPad)"]
        Audio["TutorAudio<br/>mic and speaker"]
        Voice["Live voice client<br/>(OpenAIRealtimeClient,<br/>GeminiLiveClient)"]
        Session["TutorSession<br/>tools, steering, gate"]
        Prover["LeanProver<br/>agent loop (actor)"]
        Client["LeanClient<br/>SigV4 + MCP"]
        Panel["Panel<br/>(TutorBar, LeanProofCard)"]
        Settings["Settings › Lean<br/>(LeanSettingsSection)"]
    end
    subgraph OpenAI
        Realtime["Realtime voice<br/>gpt-realtime-2.1"]
        Responses["Responses API<br/>gpt-5.5 (prover)"]
    end
    subgraph AWS["User's AWS account (manicule-cloud)"]
        URL["Lambda function URL<br/>(IAM auth)"]
        EC2["EC2 Lean server<br/>Lean REPL + Mathlib"]
    end

    Audio <--> Voice
    Voice <-->|"WebSocket"| Realtime
    Voice -->|"events, transcripts,<br/>tool calls"| Session
    Session -->|"tool results, steering,<br/>news"| Voice
    Session -->|"lean_check"| Client
    Session -->|"prove_in_lean,<br/>answer_prover"| Prover
    Prover <-->|"tool loop"| Responses
    Prover -->|"lean_check,<br/>search_mathlib"| Client
    Prover -->|"progress, questions,<br/>result"| Session
    Client -->|"signed JSON-RPC"| URL
    URL --> EC2
    Session --> Panel
    Settings -.->|"keychain, defaults"| Client
```

### Lean service and client

**The service** (manicule-cloud) is an MCP server behind a Lambda function URL with IAM auth. It has three tools:
`lean_check`, `lean_verify` and `lean_status`. Checks run against `Mathlib.Tactic` and
`Mathlib.Analysis.SpecialFunctions.Integrals.Basic`. The Lean server is an EC2 instance that stops when idle (30 minutes by default),
so the first check after a pause waits for it to start. The full contract is in `manicule-cloud/docs/api.md`.

**`LeanClient`** (`LeanService.swift`) signs each JSON-RPC POST with AWS Signature V4, using CryptoKit. A test pins its
signatures to botocore's for the same request. It waits up to 130 s for a reply. While the server starts, it asks again
after 5 s. It turns AWS refusals into plain errors: a clock that's off, or a key the deployment doesn't accept.
`LeanCheck`, `LeanVerification` and `LeanStatus` decode the results.

**Name suggestions.** When Lean reports a name it doesn't know ("Unknown constant", "Unknown identifier", or a lower-case
name it took for a variable), `LeanClient.suggestions` searches Mathlib for it and returns the closest names with their
statements. The search is a small Lean program run through `lean_check`: it filters `env.constants` by name fragments
and ranks shortest first, in about 6 s, so no extra service is needed.

**Settings › Lean** holds the endpoint URL and the prover model in user defaults, and the AWS access key, secret and
optional session token in the keychain. The Test button calls `lean_status`, which also starts a stopped server. Every
session start calls it too, to warm the server.

### The voice and its tools

The live voice runs on OpenAI Realtime (`gpt-realtime-2.1` here) or Gemini Live. With Lean set up, `TutorSession` adds
four tools to the voice's usual ones (`show_math`, page marks, plots and so on):

| Tool | What it does |
| --- | --- |
| `lean_check` | A quick check of one fact. Clean means no errors, no sorry, no timeout. Errors come back with `did_you_mean`. |
| `prove_in_lean` | Hands a claim and an approach to the prover, and waits for it to finish or ask something. |
| `answer_prover` | Gives the prover the user's answer to its question, and waits again. |
| `show_proof_step` | Typesets one step of the last checked proof in the panel: its title, explanation and formal statement. |

`prove_in_lean`, `answer_prover` and `show_proof_step` need an OpenAI API key as well, for the prover.

### The prover

`LeanProver` is an actor that runs a reasoning model (`gpt-5.5` by default, set in Settings › Lean) on OpenAI's
Responses API, in a loop like a coding agent:

- **Tools:** `lean_check`, which compiles the whole file and returns errors, sorry goals, "Try this" suggestions and
  `did_you_mean`; `search_mathlib`; `show_progress`, a line for the user; and `ask_user`, which pauses the loop.
- **Shape of a proof:** one lemma per step (`step1`, `step2`, …), each with its hypotheses, then `theorem main` proved
  from them. It may not prove `main` or a step by quoting the theorem that is the claim. That keeps the argument, which
  is the point.
- **Budget:** 8 minutes of working time, not counting time waiting for the user, and up to 40 checks. It plans at medium
  reasoning effort and fixes at low. When the budget runs out its tools are taken away, and it must report.
- **The final answer** is JSON: whether it proved it, the statement of `main`, a one-sentence idea, and the steps, each
  with a short title, a paper-style explanation, a formal statement in ordinary notation, and the lemma behind it.
- **The app's own check.** A claimed proof counts only if the final file has no `sorry`, `axiom`, `native_decide` or
  similar, has a `theorem main`, and compiles cleanly when the app sends it to Lean again.

## A proof request, end to end

```mermaid
sequenceDiagram
    actor User
    participant Voice as OpenAI Realtime
    participant App as TutorSession
    participant Prover as LeanProver
    participant Model as Responses (gpt-5.5)
    participant Lean as Lean service

    User->>Voice: "help me understand the proof that…"
    Note over Voice: reply held (create_response off)
    Voice-->>App: transcript of the turn
    App->>App: asksForProof → yes
    App->>Prover: start(claim, context)
    App->>Voice: steering: "give the idea only" + response.create
    Voice-->>User: the strategy, and "the checked proof is on its way"
    loop until Lean accepts the file
        Prover->>Model: request (tools)
        Model-->>Prover: lean_check / search_mathlib / show_progress / ask_user
        Prover->>Lean: compile the file
        Lean-->>Prover: errors, goals, suggestions
        Prover-->>App: progress → panel
    end
    Model-->>Prover: final JSON
    Prover->>Lean: the app's own check of the final file
    Prover-->>App: proof
    App->>App: outline card in the panel
    App->>Voice: notify: "proved; say the idea, offer to go through it"
    Voice-->>User: the idea, and an offer
    User->>Voice: "walk me through it"
    Voice->>App: show_proof_step(1)
    App->>App: step 1 typeset in the panel
    Voice-->>User: one sentence on step 1, then waits
```

### Steering each turn (OpenAI Realtime only)

Telling the voice model to hand proofs on wasn't enough. It spoke proofs from memory when a request was phrased as
"help me understand…". So on OpenAI, the app decides:

1. The session turns off the server's automatic reply (`turn_detection.create_response: false`). When the user stops
   speaking, `OpenAIRealtimeClient` holds the turn.
2. When the turn's transcript arrives, `TutorSession.steerTurn` reads it. `asksForProof` matches "prove", "proof",
   "show that", "why is …", "explain why", "understand the proof" and similar.
3. On a match, the app starts the prover itself, with the user's words and the recent conversation, and adds a system
   note to that turn: give the key idea only, and the checked proof is on its way. If the prover is waiting on a
   question, the note says this turn may be the answer.
4. Then the app asks for the reply. If no transcript arrives within 2.5 s, the reply goes ahead without steering.

News from a prover the app started (done, a question, failure) reaches the voice through `notify`. It sends a system
note in plain words ("the prover has finished… say its idea now"). If the user's turn is being held at that moment, the
note joins it, so one reply covers both. If the voice is mid-reply, the note waits for that reply to end.

Gemini Live answers as soon as the user stops, so it gets no steering. It relies on the instructions and the gate.

### The gate

With a prover available, `show_math`, `write_text` and `write_math` refuse anything `looksLikeProof` flags: several
lines with words such as "assume", "contradiction", "hence" or "therefore". The model is told to use `prove_in_lean`.
A derivation or a calculation passes. The gate can't stop speech, which is why steering exists.

## What the user sees

- **Progress.** While the prover works, the panel gets "Prover: …" lines for its plan and milestones, and one status
  line updated in place ("checking in Lean (7)", "searching Mathlib for even pow").
- **The proof card** (`LeanProofCard`): the claim, the idea, the steps as one-line titles, and the statement Lean
  checked. A step opens to its explanation and formal statement, then to just that step's Lean. A long press copies the
  proof or the Lean.
- **Walking through.** Each step is typeset by `show_proof_step` as the voice reaches it. The voice says one short
  sentence about it and waits.
- **Scrolling.** The panel follows new lines only while the reader is at the bottom. Scrolling up to read holds it there
  until they scroll down or speak.
- **Speaking straight away.** The microphone starts with the connection. Up to 10 s of speech heard while it is set up,
  or while it reconnects, is held and sent once it's ready.

## Keys, cost and privacy

- AWS keys and the OpenAI key stay in the device keychain. The app talks to OpenAI and to the user's own Lean
  deployment directly, with nothing in between. The Lean endpoint accepts only requests signed by an IAM user holding
  the deployment's invoke policy.
- Cost: the voice and the prover bill to the user's OpenAI account, and the Lean server bills to their AWS account while
  it runs. A proof has taken 1 to 3 minutes and 2 to 12 checks.
- The assistant log (`TutorDebug.log`) records turns, tool calls, prover progress and the final Lean. It never records
  keys.

## Where it lives

| File | What's in it |
| --- | --- |
| `Agent/LeanService.swift` | `SigV4`, `LeanClient`, result types, `LeanError`, name suggestions, `LeanSettings` |
| `Agent/LeanProver.swift` | `LeanProver` (agent loop, tools, budget, final check), `LeanProof`, Mathlib search program |
| `Agent/LeanProofCard.swift` | The proof card |
| `Agent/LeanSettingsSection.swift` | Settings › Lean |
| `Agent/TutorSession.swift` | The four tools, steering, the gate, progress lines, prover news, instructions |
| `Agent/LiveVoice.swift` | Held replies, `replyToTurn`, `notify`, `HeldAudio` |
| `Agent/TutorBar.swift` | Panel rendering and scrolling |
| `ManiculeTests/LeanServiceTests.swift` | Signing, replies, errors, the client against a stub server |
| `ManiculeTests/LeanProverTests.swift` | The agent loop against stub servers, suggestions, the gate, steering, cards |

## Known limits

- The voice model's own judgement still matters for anything that isn't recognised as a proof request, and on Gemini.
- `asksForProof` works on keywords. It catches the phrasings seen so far, and could miss others or catch a stray "why is".
- The prover's statement of `main` can be weaker or differently framed than what the user meant. The card shows it, so
  the user can judge.
- Checks use a fixed subset of Mathlib. `full_mathlib` exists in the service but the app doesn't use it yet.
- Steering adds about half a second before each reply on OpenAI, while the transcript arrives.
