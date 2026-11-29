# GEMMA C Desktop — TODO

Branch: \`gemma-c\`
Repository: \`E-ui-cell/mira\`
Implementation: \`gemma/gemma.c\`
Target: a tiny native C desktop application, not a terminal emulator.

## Product goal

Turn the existing GEMMA C client into a lightweight native GUI assistant.

The application should feel like a simple text editor with an assistant conversation:
- a readable response/transcript area;
- a multiline text input editor;
- ordinary buttons and menus for Send, Stop, New/Clear, Attach, Copy, Save/Export and settings;
- provider, model and reasoning-effort selectors;
- visible permission mode, request status, elapsed time and token usage;
- useful keyboard shortcuts, clipboard support, file dialogs and drag/drop where native support is practical.

Do not build a terminal emulator, a pseudo-console, a browser shell, or an Electron-style application. The GUI is a desktop editor/window around the existing agent.

## Constraints and design rules

- Keep the implementation in C. Avoid a mandatory C++ or managed-runtime layer.
- Keep the executable and runtime footprint small. Prefer operating-system APIs over bundled frameworks.
- Windows GUI: native Win32 controls, common controls and GDI. No external GUI toolkit, Electron, Chromium, Node.js or npm.
- Linux GUI: X11/Xorg native backend. Use Xlib and the minimum additional X11 libraries actually needed. Do not require GTK, Qt, Electron or a web runtime.
- Keep the agent/core independent of the GUI backend. The same request, provider, tool and session logic must serve both frontends.
- Preserve a portable C core. Use explicit platform backends for windows, input, clipboard, process execution, filesystem paths and dialogs.
- Preserve Windows 7 SP1 compatibility unless a specific feature is documented as requiring a newer Windows version.
- Keep API keys, OAuth tokens and private prompt data out of logs and diagnostics.
- Never bypass permission approval or Windows UAC. GUI buttons must use the same permission policy as model-requested tools.
- Do not silently change provider/model/effort or conversation state.
- CI compilation and source checks are useful, but they do not replace the user's real GUI acceptance test.

## Existing C baseline (confirmed on this branch)

- [x] Single-file C client at \`gemma/gemma.c\` (about 59 KB at the time this TODO was written).
- [x] Embedded JSON tokenizer/parser; no external JSON package.
- [x] HTTP requests using libcurl.
- [x] OAuth/PKCE helpers using the platform crypto APIs (OpenSSL on Unix-like systems; Windows bcrypt in the Windows build).
- [x] Antigravity OAuth token reuse, refresh and interactive login.
- [x] Gemini Developer API provider using \`GEMINI_APIJ\`.
- [x] Antigravity and Gemini model discovery/selection.
- [x] Gemini 3/2.5 effort handling.
- [x] Provider-specific Google Search behavior and grounding metadata checks.
- [x] Gemini function-calling loop.
- [x] Basic \`run_command\`, \`quick_web\` and \`web_search\` tools.
- [x] ASK/AUTOPILOT permission modes for local command execution.
- [x] Session save/load/export.
- [x] CLI input editing, command Tab completion and multiline input mode.
- [x] CLI self-test and Windows/macOS/Linux compile workflows.

The current application is still console-based. The C provider set is also narrower than the PowerShell GEMMA provider set.

## Phase 1 — Separate the agent core from the console frontend

- [ ] Identify and document the public state and function boundaries in the current \`gemma.c\`.
- [ ] Separate GUI-independent code from console input/output without changing request semantics:
  - provider configuration and model selection;
  - HTTP transport and streaming/event handling;
  - OAuth and token persistence;
  - request/response parsing;
  - conversation history and session persistence;
  - tool registry, dispatch and permission checks;
  - usage, timing and error reporting.
- [ ] Define a small frontend-neutral interface for:
  - submit prompt;
  - receive text/reasoning/status/usage events;
  - receive tool-approval requests;
  - approve/deny tool execution;
  - cancel the active request;
  - update provider/model/effort/settings;
  - load/save/clear conversation state.
- [ ] Keep the CLI frontend working during the transition as a temporary test harness. Do not let CLI assumptions leak into the core.
- [ ] Avoid unnecessary framework/module architecture. Split files only where it creates a clear boundary or materially improves testing.

## Phase 2 — Native desktop GUI

### Windows

- [ ] Create a native Win32 application window with a normal menu/toolbar and resizable layout.
- [ ] Use native Windows controls for buttons, menus, selectors, dialogs and text editing.
- [ ] Main conversation area: readable selectable text, scrolling, links, code blocks and copy support.
- [ ] Input area: real multiline editor with caret, selection, clipboard, undo/redo, keyboard shortcuts and resize behavior.
- [ ] Add Send and Stop actions. Enter/Ctrl+Enter behavior must be configurable or clearly defined; Shift+Enter should support a newline.
- [ ] Add New/Clear, Attach, Copy response, Save/Export and Settings actions.
- [ ] Add provider/model/effort selectors and ASK/AUTOPILOT control with a clear current-state indicator.
- [ ] Add status display for active model, elapsed time, streaming/working state and token usage.
- [ ] Use native file-open/save dialogs and support image/file attachments.
- [ ] Ensure closing the window, cancelling a request and stopping a tool have distinct, predictable behavior.
- [ ] Keep GUI support compatible with the Windows 7 baseline; verify every Win32 control/API used against that baseline.

### Linux / Xorg

- [ ] Create an X11/Xorg window backend using Xlib and native X11 facilities.
- [ ] Implement the same visible layout and user actions as the Windows frontend.
- [ ] Use the system clipboard selection mechanisms; support PRIMARY and CLIPBOARD where practical.
- [ ] Implement file selection through the minimum appropriate desktop interface without making a desktop portal or toolkit mandatory.
- [ ] Handle window close, resize, focus, keyboard input, selection, redraw and scaling correctly.
- [ ] Make the X11 backend optional at build time so the portable core can still be built/tested without X headers installed.

### Shared GUI behavior

- [ ] Keep the UI responsive while network requests and tools run. No blocking HTTP, shell or file operations on the UI thread.
- [ ] Stream response events into the transcript without corrupting the input editor or moving its caret.
- [ ] Stop must cancel the active network operation and stop/terminate an active child process when appropriate.
- [ ] Keep the transcript and input as separate editor controls/regions; do not simulate a terminal prompt.
- [ ] Preserve selection, scrolling and input contents while status updates arrive.
- [ ] Render plain text first. Add lightweight Markdown presentation for headings, lists, quotes, inline code, fenced code and tables without introducing a browser engine.
- [ ] Code blocks must be selectable and copyable; offer a save action with a suitable extension.
- [ ] Keep theme support simple: system/default theme plus a small set of readable light/dark choices.
- [ ] Do not add animations, effects, background polling or a spinner unless they materially improve interaction.

## Phase 3 — Provider parity with GEMMA

The current C client implements Antigravity and Gemini API only. Bring it toward parity with the existing PowerShell GEMMA provider architecture.

- [ ] Preserve the existing Antigravity OAuth flow, token storage/refresh and model discovery.
- [ ] Preserve Gemini Developer API behavior and \`GEMINI_APIJ\` key lookup.
- [ ] Add the OpenAI provider and its supported request/response format.
- [ ] Add the Groq provider and its supported OpenAI-compatible request/response format.
- [ ] Add a reusable OpenAI-compatible API adapter for providers that genuinely share that protocol; keep provider-specific differences explicit.
- [ ] Inventory the other providers supported by the current PowerShell GEMMA before adding them. Do not claim compatibility based only on a similar endpoint URL.
- [ ] Keep the \`provider:model\` selection model consistent across CLI and GUI.
- [ ] Add fast local model selection; do not fetch remote catalogs every time the user opens the selector.
- [ ] Refresh model lists explicitly or when the cache is stale and refresh is requested.
- [ ] Preserve provider-specific reasoning/effort mapping. Do not send unsupported fields.
- [ ] Preserve streaming, cancellation, usage accounting, HTTP status, structured errors and request IDs where available.
- [ ] Preserve API-key candidate ordering/rotation where configured. Never display or log key contents.
- [ ] Keep grounding provider-specific: Antigravity native Google Search; Gemini API agentic search only where configured. Never report successful grounding without returned grounding metadata.

## Phase 4 — Tool and execution parity

Build a single tool registry and permission layer shared by the GUI and any retained CLI frontend.

- [ ] Preserve function-call batching and the tool-call loop, including multiple calls in one model turn.
- [ ] Add a platform abstraction for command execution:
  - Windows: support CMD and PowerShell; choose the appropriate shell for the requested task rather than forcing one shell for everything.
  - Linux: support Bash and normal POSIX commands.
  - Keep shell selection explicit and report the actual executable/shell used.
- [ ] Replace fragile shell-pipe-only process handling with a child-process abstraction that captures stdout, stderr, exit code, working directory and process ID.
- [ ] Support cancellation, timeouts and safe handling of long-running processes.
- [ ] Preserve ASK/AUTOPILOT semantics and explicit approval. AUTOPILOT is not permission to bypass operating-system security.
- [ ] Add a clear approval dialog showing the exact command, shell, working directory and whether elevation is requested.
- [ ] Windows elevated operations must go through the normal UAC consent flow.
- [ ] Port the current GEMMA capabilities where there is a meaningful native implementation:
  - file read/write/search and file attachments;
  - clipboard read/write, only when requested and approved;
  - process/system/network inspection;
  - application launch and window discovery/activation;
  - Windows UI Automation and settings integration;
  - Linux equivalents where the platform provides a safe, useful interface;
  - quick web lookups and configured web search;
  - skills/instructions loaded on demand.
- [ ] Keep platform-only tools clearly identified. Do not pretend Windows UI Automation or Windows Settings commands exist on Linux.
- [ ] Keep tool schemas concise and provider-neutral. Add provider-specific schema conversion at the adapter boundary.
- [ ] Every state-changing tool must use the same permission gate regardless of whether it was launched from a button or requested by the model.

## Phase 5 — Editing, files and sessions

- [ ] Implement drag/drop and file attachment through native platform events.
- [ ] Support text files and image attachments; detect MIME types and reject unsupported/oversized files with a clear message.
- [ ] Keep binary attachments out of text serialization unless the provider requires an inline representation.
- [ ] Preserve conversation history and RAM-only session behavior.
- [ ] Add clear/new session, import/export and safe save paths.
- [ ] Keep raw model response available separately from rendered presentation.
- [ ] Add copy response, copy code block and save code block actions.
- [ ] Add diff/file-context support from the current GEMMA feature set.
- [ ] Make history/session persistence explicit and predictable; do not silently store credentials or attachment contents in logs.

## Phase 6 — Build, packaging and performance

- [ ] Keep the Windows GUI build free of external GUI toolkit dependencies. Use native Win32.
- [ ] Linux desktop build should require Xorg/Xlib only for the GUI backend, plus the selected HTTP/crypto dependencies.
- [ ] Reassess the current libcurl/OpenSSL dependency split. Prefer native Windows networking/crypto APIs if this materially reduces Windows deployment size without creating a second fragile HTTP stack. Do not rewrite transport solely for ideology.
- [ ] Produce small release binaries and package only required runtime files.
- [ ] Build x64 Windows first; preserve the Windows 7 API baseline. Add other architectures only when tested.
- [ ] Build Linux x64 against the declared minimum X11 baseline.
- [ ] Keep a headless/core self-test path that does not require opening a GUI.
- [ ] Measure binary size, startup time, idle memory and request-time memory. Record actual measurements rather than estimates.
- [ ] No Node.js, npm, Chromium, Electron, WebView runtime, Python or shell interpreter as a mandatory application runtime.
- [ ] Keep the source and build process understandable; avoid code generation and build-system complexity unless needed.

## Phase 7 — Verification and acceptance

### Automated checks

- [ ] Compile the portable core with warnings enabled.
- [ ] Run the existing self-test and extend it for every new provider, tool schema and platform abstraction.
- [ ] Add unit tests for JSON parsing, payload construction, response parsing, streaming event handling, tool dispatch and session serialization.
- [ ] Add Windows compile checks for the Windows 7 API baseline.
- [ ] Add Linux compile checks with and without X11 development headers.
- [ ] Add tests for HTTP errors, malformed responses, empty responses, cancellation, tool failures and permission denials.
- [ ] Keep build CI separate from the user's interactive acceptance tests.

### User acceptance tests (required)

- [ ] User launches the actual Windows GUI build and confirms startup, window layout, input editing and basic navigation.
- [ ] User sends normal prompts through Antigravity and Gemini API.
- [ ] User tests each added API provider with a real configured account.
- [ ] User confirms streaming is smooth and the input editor remains usable.
- [ ] User confirms tool approval, denial, AUTOPILOT and Stop behavior.
- [ ] User tests CMD, PowerShell and Bash on their respective operating systems.
- [ ] User tests file attachments, clipboard, sessions, copy/save and Markdown/code display.
- [ ] User launches and tests the Linux/Xorg build on a real Xorg desktop.
- [ ] Fix reported UI/runtime defects before moving to the next feature group.

No feature is accepted merely because it compiles or passes a source-level test. The user is the interactive acceptance tester.

## Out of scope

- [ ] No Electron, Chromium, browser-based UI, Node.js or npm runtime.
- [ ] No bundled terminal emulator or custom terminal shell.
- [ ] No mandatory GTK/Qt dependency.
- [ ] No mandatory background service or local daemon.
- [ ] No forced installation of another coding agent.
- [ ] No provider/client impersonation to bypass third-party service restrictions.
- [ ] No speculative feature expansion before the native editor, core separation, providers and tool execution work reliably.

## First implementation checkpoint

- [ ] Confirm this TODO against the current C source and the PowerShell GEMMA feature set.
- [ ] Choose and document the minimal Win32 and X11 control strategy before implementation.
- [ ] Define the frontend-neutral core event interface.
- [ ] Build the first Windows window with transcript, multiline input and Send/Stop buttons while keeping the existing C request/tool core intact.
- [ ] Get that first GUI build in front of the user for interactive testing before expanding the feature set.
