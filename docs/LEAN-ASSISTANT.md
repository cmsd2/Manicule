# Checking maths in Lean and computing in Maxima: how the assistant does it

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

- **Calculations.** Integrals, derivatives, solutions, simplifications and values come from Maxima, the computer
  algebra system, on the same server. The panel shows the calculation and its result, typeset, with any plot.

One rule runs through the design, from testing with real users: the user sees no proof that Lean hasn't checked, and no
result that Maxima didn't compute. The voice may name a strategy from memory. It may not state, show or speak a proof's
steps unless they came from Lean, or give a calculation's answer unless it came from Maxima.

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

**The service** (manicule-cloud) is an MCP server behind a Lambda function URL with IAM auth. It has four tools:
`lean_check`, `lean_verify`, `lean_status` and `lean_search`, an index of Mathlib's names and statements searched by
name fragments and by meaning. Checks run against `Mathlib.Tactic` and
`Mathlib.Analysis.SpecialFunctions.Integrals.Basic`. The Lean server is an EC2 instance that stops when idle (30 minutes by default),
so the first check after a pause waits for it to start. The full contract is in `manicule-cloud/docs/api.md`.

**`LeanClient`** (`LeanService.swift`) signs each JSON-RPC POST with AWS Signature V4, using CryptoKit. A test pins its
signatures to botocore's for the same request. It waits up to 130 s for a reply. While the server starts, it asks again
after 5 s. It turns AWS refusals into plain errors: a clock that's off, or a key the deployment doesn't accept.
`LeanCheck`, `LeanVerification` and `LeanStatus` decode the results.

**Search.** `LeanClient.search` asks `lean_search` by name fragments and by Lean statements, in one call. Search by
meaning uses OpenAI embeddings of every Mathlib statement, held by the service. A deployment without the index answers
names through a small Lean program run by `lean_check` instead, which filters `env.constants` in several seconds.

**Name suggestions.** When Lean reports a name it doesn't know ("Unknown constant", "Unknown identifier", or a lower-case
name it took for a variable), `LeanClient.suggestions` searches Mathlib for it and returns the closest names with their
statements.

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
| `maxima_evaluate` | Runs Maxima on the user's server and shows the calculation and its result in the panel. |

`prove_in_lean`, `answer_prover` and `show_proof_step` need an OpenAI API key as well, for the prover.

### The prover

`LeanProver` is an actor that runs a reasoning model (`gpt-5.5` by default, set in Settings › Lean) on OpenAI's
Responses API. Settings › Lean can also ask OpenAI for its priority tier, which answers sooner and costs more per token.
The model writes the Lean and decides what to try next. The app around it, its harness, does the rest, and the next
section describes it.

- **Budget:** 8 minutes of working time, not counting time waiting for the user, and up to 40 checks. It plans at medium
  reasoning effort and fixes at low. When the budget runs out its tools are taken away, and it must report.
- **The final answer** is JSON: whether it proved it, the statement of `main`, a one-sentence idea, and the steps, each
  with a short title, a paper-style explanation, a formal statement in ordinary notation, and the lemma behind it. It
  doesn't repeat the Lean: the app keeps the last file Lean accepted cleanly, and that is the proof.
- **The app's own check.** A claimed proof counts only if that file has no `sorry`, `axiom`, `native_decide` or
  similar, has a `theorem main`, keeps to the agreed plan, uses no lemma that proves the claim outright, and compiles
  cleanly when the app sends it to Lean again.

## The prover's harness

The harness is everything around the model: the tools it can call, what each call returns, the file and the plan it
works against, the rules the app enforces in code rather than in the prompt, and the budget. The design follows coding
agents such as Claude Code, a loop of act, observe and fix that keeps going until the work is done. Almost every part
below came from watching the √2 proof go wrong or run slowly and changing the harness, with the model unchanged.

### The loop

```mermaid
flowchart TD
    Start(["claim and agreed approach"]) --> Plan["set_plan: one lemma per step, proved by sorry,<br/>and main proved from the steps"]
    Plan --> Shape{"Lean: does it compile? Does main use every step?<br/>Is any step the claim itself?"}
    Shape -- "no: errors back to the prover" --> Plan
    Shape -- yes --> Review{"Reviewer: do the steps carry out<br/>the agreed approach?"}
    Review -- "no: problems back, shown to the user" --> Plan
    Review -- yes --> Fixed["Plan fixed. The skeleton becomes the file."]
    Fixed --> Edit["lean_edit: only the declarations that changed"]
    Edit --> Check["Lean checks the file, with the probe after it"]
    Check --> Back["Errors by declaration, a status for each one,<br/>suggestions, departures from the plan"]
    Back -- "still to fix" --> Edit
    Back -- "a step is false or stuck" --> Ask["ask_user, with the evidence<br/>and the plan it would try instead"]
    Ask -- "user agrees" --> Plan
    Back -- "all clean" --> Answer["Final JSON: idea and steps"]
    Answer --> Own["The app checks the last clean file again"]
    Own --> Card(["Proof card"])
```

`search_mathlib` and `show_progress` can come at any point, and a `lean_check` of a file with no `main` is a try-out
that leaves the file alone.

### Tools

| Tool | What the model sends | What the harness does |
| --- | --- | --- |
| `set_plan` | The skeleton | Checks it in Lean with the probe, refuses a step that states the claim or a `main` that skips a step, searches Mathlib by main's statement, and has a reviewer read the statements and main's proof against the approach (about 1–2 s). On acceptance it fixes the statements and makes the skeleton the file. |
| `lean_edit` | Whole declarations | Puts each in place of the one with the same name, a new helper before the next one it replaces or before `main`, then checks the file. |
| `lean_check` | A whole file | Checks it and makes it the file. Once there's a plan, a file with no `main` is a try-out, checked on its own. |
| `search_mathlib` | Name fragments, a Lean statement of the lemma wanted, or both | Sends every search of the turn to the service's index in one call: names, statements, and each statement's own fragments, with what both find ranked first. Says when search by meaning is still loading or only covers part of Mathlib. |
| `show_progress` | A sentence | Puts it in the panel. |
| `ask_user` | A question | Pauses the loop. The voice asks the user, and their answer resumes it and joins the agreed approach. |

### What the harness holds

| State | What it's for |
| --- | --- |
| The file | The last file checked. `lean_edit` changes it, so the model never has to write it out again. |
| The last clean file | The proof. The final answer refers to it rather than repeating the Lean. |
| The plan | The statements of the steps and of `main`, fixed once accepted. |
| The agreed approach | What the voice handed over, plus each question the prover asked and the user's answer. The reviewer checks plans against it. |
| Off-limits lemmas | Mathlib lemmas that prove the claim outright, found by searching on main's statement. |
| The budget | Working time and checks. When it's spent, the tools are withdrawn and the model must answer. |

### What comes back

Lean judges correctness. A model judges one thing only: whether a plan carries out the agreed approach. Every check
tells the prover:

- **Where.** Each error and open goal names its declaration and its line within it: "line 6 (step1, its line 4)".
- **What's left.** Each declaration's status: checks, error or sorry. The log records which are still to fix.
- **What Lean suggests.** "Try this" from `exact?` and the like, and `did_you_mean`: for a name Lean doesn't know, the
  closest names in Mathlib with their statements, from the index.
- **Where the file leaves the plan.** A changed or missing statement, or a step `main` no longer uses, quoted against
  what the plan says. The check isn't clean until it matches.
- **Facts, not errors, about shortcuts.** Mathlib may prove the claim outright. `set_plan` names those lemmas under
  `mathlib_has` as information. Only a file that actually uses one is refused.

### The probe

Rules about which lemmas a proof uses can't be checked by reading its text, because `simp`, `exact?` and dot notation
use lemmas the text never names. So when there's a plan, or a lemma is off limits, every check carries a short Lean
program after the file. It walks the proof terms of the file's own declarations with `getUsedConstantsAsSet` and prints
which of them each one uses, and any off-limits lemma it finds. From that the app knows whether `main` reaches every
step, and which declaration used which banned lemma. The probe adds about 0.1 s to a check.

### Rules in code, not in the prompt

The brief asks for all of these, and the harness enforces them whatever the model does:

- No `sorry`, `axiom`, `native_decide` or similar in the final file, which must have a `theorem main`.
- The final file compiles cleanly when the app checks it again.
- The plan's statements don't change, and `main` uses every step.
- No lemma that proves the claim outright, wherever it hides.
- A proof reported without a plan is sent back once to go through `set_plan`.

One rule stays with the model: when a step won't go through, it must test whether the step is false (with `decide`,
`norm_num` or by proving its negation) and then ask the user rather than change approach on its own. The reviewer is
the backstop, since any new plan must still carry out the agreed approach.

### Where the time goes

A Lean check takes 0.3–1.8 s, and a turn's searches about 1 s. A model round takes 2–12 s, mostly in proportion to how
much it writes. Model rounds are about 90% of a proof's time, so the harness works to cut rounds and written tokens:

- **Searches in one call.** Separate requests each started a cold Lambda: three searches took 3.8–4.7 s, and now take
  about 1.1 s. The brief asks for a turn's searches to be sent together, which saves a round each.
- **Edits, not files.** Writing the whole file each round cost 700–1,000 tokens, 8–12 s. An edit sends one lemma.
- **No repeated Lean.** The final answer used to repeat the whole file: 1,415 tokens and 14 s, now 438 tokens and 5 s.
- **Priority tier.** Rounds about 40% shorter, at a higher price, when switched on.

### How it got here

Each row is one run of the √2 proof, and runs vary a lot, so read the times as rough.

| Change | Time | Checks | What it showed |
| --- | --- | --- | --- |
| First loop, Mathlib searched by a Lean program | 60–176 s | 2–12 | Searches took about 30 s of a 60 s run. |
| Searches batched into one program | not timed | not timed | Searches down to 7.6 s. |
| The service's search index | 53 s | 2 | Searches 0.4 s; about 51 s of model rounds. |
| No repeated Lean, priority tier | 39 s | 6 | Rounds averaged 4.1 s instead of 7.3 s. |
| Search by statement | 52 s | 7 | Proved it with `irrational_sqrt_natCast_iff`: correct, but not the argument. |
| A reviewer reads the finished proof | about 130 s | 13 | Sent a correct parity proof back twice because Mathlib has the result. |
| Plan first | 83 s | 8 | The parity argument. The plan review took 1.2 s. |
| Searches sent together | 188 s | 16 | Every round rewrote the whole file, 8–12 s each. |
| `lean_edit` | 139 s | 11 | Two try-outs replaced the file and cost 25–35 s; fixed since. |

What didn't work, and what replaced it:

- **A rule in the brief.** "Don't prove main by a theorem that is the claim." The model used a generalisation of the
  claim and treated it as a step.
- **A ban by similarity alone.** Restatements of the claim score 0.82–0.89 against main's statement, but that
  generalisation scored 0.66, below unrelated lemmas.
- **A review of the finished proof.** It came too late, judged without evidence, and each send-back cost a round of
  rework.

What worked was moving the judgement earlier and making it smaller: a plan of a few statements, reviewed once in about
a second, then held by code.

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
    Prover->>Model: request (tools)
    Model-->>Prover: set_plan (skeleton)
    Prover->>Lean: check the skeleton, with the probe
    Prover->>Model: reviewer: does the plan carry out the approach?
    loop until Lean accepts the file
        Model-->>Prover: lean_edit / search_mathlib / show_progress / ask_user
        Prover->>Lean: check the file, with the probe
        Lean-->>Prover: errors by declaration, goals, suggestions
        Prover-->>App: progress → panel
        Prover->>Model: results
    end
    Model-->>Prover: final JSON
    Prover->>Lean: the app's own check of the final file
    Prover-->>App: proof
    App->>App: outline card in the panel
    App->>Voice: notify: "proved, say the idea, offer to go through it"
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
2. When the turn's transcript arrives, `TutorSession.steerTurn` has the turn classifier sort it (see "Sorting each
   turn" below), with keyword matching as the fallback.
3. On a match, the app starts the prover itself, with the user's words and the recent conversation, and adds a system
   note to that turn: give the key idea only, and the checked proof is on its way. If the prover is waiting on a
   question, the note says this turn may be the answer.
4. Then the app asks for the reply. If no transcript and verdict arrive within 3.5 s, the reply goes ahead without steering.

News from a prover the app started (done, a question, failure) reaches the voice through `notify`. It sends a system
note in plain words ("the prover has finished… say its idea now"). If the user's turn is being held at that moment, the
note joins it, so one reply covers both. If the voice is mid-reply, the note waits for that reply to end.

Gemini Live answers as soon as the user stops, so it gets no steering. It relies on the instructions and the gate.

### Sorting each turn

Which turns count as proof or calculation requests is decided by a small, fast model, `TurnClassifier`
(`gpt-5.4-nano` by default, set with `defaults write com.freyphilipp.Manicule tutor.classifier.model <name>`). It reads
the user's latest turn with the few before it and answers proof, calculation or other. So "multiply out x plus y to
the tenth", or "now do it for 12" after a calculation, reach Maxima however they're phrased. It runs while the reply is
held, with the least reasoning the model allows, and gives up after 2 s. The transcript usually arrives in about 0.5 s,
and the reply goes ahead unsteered 3.5 s after the user stops speaking. A debug build launched with
`-classifierBenchmark` classifies four sample turns with each candidate model and logs the scores. On the last run all
four candidates got 4/4. gpt-5.4-nano answered in 0.60–0.82 s, gpt-4o-mini in 0.55–0.78 s, gpt-4.1-mini in 0.52–1.12 s
and gpt-5-nano in 0.96–2.76 s. So with gpt-5.4-nano a steered turn waits about 1.3 s.

When it can't answer in time, or is refused, the keyword lists decide instead: `asksForProof` ("prove", "show that",
"why is…") and `asksForCalculation` ("integral", "solve", "expansion", "work out", "what is 17…"). The log records each
turn's kind, what decided it and how long it took. A calculation gets a system note telling the voice to compute it with
`maxima_evaluate` before answering, never from memory. Neither way stops a voice that ignores the note; the
instructions say the same, and on Gemini they act alone.

## Computing with Maxima

The manicule-cloud service also runs Maxima, with `maxima_evaluate`, `maxima_docs` and `maxima_packages`. The app uses
`maxima_evaluate` as the voice's tool:

- **A notebook per session.** Each call starts a fresh Maxima on the server, so the app keeps the session's cells that
  ran cleanly and sends them all with each new one: definitions carry over. The service keeps recent runs, so only the
  new cell is worked out, about 0.2 s once the server is warm. A cell that fails is dropped, and `fresh` starts over.
  The app keeps the newest cells within the service's limits (200 cells, 64 KB).
- **The panel card** (`MaximaCard`) shows the Maxima that ran, then the result typeset, then anything it printed.
  Maxima writes TeX in its own dialect, so `MaximaTeX` rewrites `{a \over b}` as `\frac{a}{b}`, its plain-TeX matrices
  as `pmatrix`, and `{\it x}` as `\mathit{x}`. A result the panel's typesetter still can't set is shown in Maxima's
  one-line form.
- **Plots.** `ax_draw2d` returns a Plotly figure, which the card draws with Swift Charts: lines and points, with
  titles. `plot2d` returns gnuplot's SVG, which the app can't draw, so the voice is told to use `ax_draw2d` for the
  panel, or `plot_graph` for a graph on the page the user keeps.
- **Errors.** A Maxima error comes back to the voice with the message, and it is told to fix the code and try again,
  never to give a result Maxima didn't.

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
  it runs. A proof of √2's irrationality has taken 40 s to 3 minutes and 6 to 16 checks.
- The assistant log (`TutorDebug.log`) records turns, tool calls, prover progress and the final Lean. It never records
  keys.

## Where it lives

| File | What's in it |
| --- | --- |
| `Agent/LeanService.swift` | `SigV4`, `LeanClient`, search, result types, `LeanError`, name suggestions, `LeanSettings` |
| `Agent/LeanProver.swift` | `LeanProver` (the harness: loop, tools, plan, edits, probe, review, budget, final check), `LeanProof` |
| `Agent/LeanProofCard.swift` | The proof card |
| `Agent/MaximaCard.swift` | The Maxima card, its plot, the TeX conversion and line breaking |
| `Agent/TurnClassifier.swift` | Sorts each held turn into proof, calculation or other |
| `Agent/LeanSettingsSection.swift` | Settings › Lean |
| `Agent/TutorSession.swift` | The four tools, steering, the gate, progress lines, prover news, instructions |
| `Agent/LiveVoice.swift` | Held replies, `replyToTurn`, `notify`, `HeldAudio` |
| `Agent/TutorBar.swift` | Panel rendering and scrolling |
| `ManiculeTests/LeanServiceTests.swift` | Signing, replies, errors, the client against a stub server |
| `ManiculeTests/MaximaTests.swift` | TeX conversion and typesetting, results, plots, the notebook, steering |
| `ManiculeTests/LeanProverTests.swift` | The harness against stub servers: plans, edits, the probe, search, the gate, steering, cards |

## Known limits

- The voice model's own judgement still matters for anything that isn't recognised as a proof request, and on Gemini.
- `asksForProof` works on keywords. It catches the phrasings seen so far, and could miss others or catch a stray "why is".
- The prover's statement of `main` can be weaker or differently framed than what the user meant. The card shows it, so
  the user can judge.
- Checks use a fixed subset of Mathlib. `full_mathlib` exists in the service but the app doesn't use it yet.
- Steering adds about half a second before each reply on OpenAI, while the transcript arrives.
- The restatement threshold can name an unrelated lemma that happens to score high (`Nat.sum_range_mul_choose` for the
  sum of `0..n`). That costs nothing unless the proof needed it. The plan review is a model's judgement. After three
  plans the next one stands as it is.
