# mobile-kit

Shared platform-capability code for the Suri native clients (PiMath,
Lodestar). The kit is the ONLY place platform shells and native-control
wrappers live - apps consume, never re-implement.

## Layout
- swift/ - the Swift package (iOS 17+, iPad via the same code)
- android/ - future Kotlin module; same capability coverage, own idiom

## Docs
- docs/model-probe-contract.md - the five rules every app's startup model probe
  must follow. A contract, deliberately not a shared library: the three
  implementations differ legitimately in roles and endpoint families.

## Contents
- AppShell: the native tab shell. iOS 18+ gets user customization
  (drag in/out, persisted per account) and iPad sidebars; iOS 26+ adds
  the scroll-minimizing bar (tabBarMinimizeBehavior is iOS 26, not 18 -
  the SDK is ground truth); iOS 17 gets fixed tabs. The availability
  fork lives here ONCE.
- NativePolish: one-line native modifiers (verdict/failure haptics).
- NativeEmptyState: ContentUnavailableView wrapper with brand tint.
- MobileCore: transport, the API client, JSON coding, and the shared
  service contracts.
- MobileVoice: the press-to-talk engine - VoiceRecorder, the live
  recognition client, and VoiceInputController (the idle/preparing/
  recording/cancelPending/finishing state machine) plus its overlay.
- MobileChat: the chat surface both apps share, with theme and copy
  injected by the host:
  - ChatMarkdown - block parsing and inline rendering (no raw markdown).
  - ChatBubble - message model, state footer, typing dots, accessory slot.
  - ChatComposer - text field, tap-to-type / hold-to-record, placeholder
    typing effect, mode toggle, send/stop, attachment tray.
  - ChatTranscript - lazy rows, end sentinel, bottom settling, and the
    back-to-latest button.

Rule: a platform capability lands here first, both apps upgrade together.
The chat interaction contract (composer behavior, bubble states, markdown,
scroll) is shared; brand palette, copy, and domain rendering stay in the app.
