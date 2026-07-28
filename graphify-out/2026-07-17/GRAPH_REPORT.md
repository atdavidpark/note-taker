# Graph Report - note-taker  (2026-07-17)

## Corpus Check
- 26 files · ~29,887 words
- Verdict: corpus is large enough that graph structure adds value.

## Summary
- 285 nodes · 553 edges · 16 communities (14 shown, 2 thin omitted)
- Extraction: 95% EXTRACTED · 5% INFERRED · 0% AMBIGUOUS · INFERRED: 26 edges (avg confidence: 0.8)
- Token cost: 0 input · 0 output

## Community Hubs (Navigation)
- AppState
- View
- SummaryProvider
- NoteTakerError
- TranscriptSegment
- TranscriptionEngine
- MicRecorder
- HotKeyCenter
- SystemAudioRecorder
- NoteTaker
- Package.swift
- make-app.sh
- SummaryProvider
- MeetingFile
- AudioSink
- ReminderCenter

## God Nodes (most connected - your core abstractions)
1. `AppState` - 50 edges
2. `NoteTakerError` - 18 edges
3. `SummaryProvider` - 18 edges
4. `MeetingFile` - 17 edges
5. `PlaybackController` - 15 edges
6. `TranscriptionEngine` - 15 edges
7. `LibraryView` - 13 edges
8. `TranscriptSegment` - 12 edges
9. `ReminderCenter` - 12 edges
10. `Meeting` - 11 edges

## Surprising Connections (you probably didn't know these)
- `AppState` --calls--> `CaptureGate`  [INFERRED]
  Sources/NoteTaker/AppState.swift → Sources/NoteTaker/AudioSink.swift
- `AppState` --calls--> `MeetingStore`  [INFERRED]
  Sources/NoteTaker/AppState.swift → Sources/NoteTaker/MeetingStore.swift
- `AppState` --calls--> `ReminderCenter`  [INFERRED]
  Sources/NoteTaker/AppState.swift → Sources/NoteTaker/Reminders.swift
- `LibraryView` --calls--> `PlaybackController`  [INFERRED]
  Sources/NoteTaker/LibraryView.swift → Sources/NoteTaker/PlaybackController.swift
- `MeetingSettings` --calls--> `MeetingStore`  [INFERRED]
  Sources/NoteTaker/SettingsView.swift → Sources/NoteTaker/MeetingStore.swift

## Import Cycles
- None detected.

## Communities (16 total, 2 thin omitted)

### Community 0 - "AppState"
Cohesion: 0.10
Nodes (18): CaseIterable, AppState, Bool, Date, Never, String, TimeInterval, URL (+10 more)

### Community 1 - "View"
Cohesion: 0.19
Nodes (9): AVAudioPlayer, ObservableObject, PlaybackController, Bool, Never, Task, TimeInterval, URL (+1 more)

### Community 2 - "SummaryProvider"
Cohesion: 0.27
Nodes (6): CalendarTitles, MeetingStore, Date, Int, String, URL

### Community 3 - "NoteTakerError"
Cohesion: 0.16
Nodes (18): Any, LocalizedError, OSStatus, NoteTakerError, coreAudio, microphoneAccessDenied, microphoneUnavailable, missingAPIKey (+10 more)

### Community 4 - "TranscriptSegment"
Cohesion: 0.12
Nodes (22): AttributedString, Identifiable, KeyMoment, Meeting, SpeakerSource, me, others, Date (+14 more)

### Community 5 - "TranscriptionEngine"
Cohesion: 0.20
Nodes (11): AnalyzerInput, AsyncStream, AVAudioConverter, Locale, Sendable, AVAudioFormat, AVAudioPCMBuffer, String (+3 more)

### Community 6 - "MicRecorder"
Cohesion: 0.13
Nodes (11): EventKit, Foundation, Security, AnthropicLocalAuth, Credential, Bool, String, URL (+3 more)

### Community 7 - "HotKeyCenter"
Cohesion: 0.10
Nodes (18): App, AppKit, Carbon.HIToolbox, Equatable, Scene, Status, idle, preparing (+10 more)

### Community 8 - "SystemAudioRecorder"
Cohesion: 0.31
Nodes (7): AudioBufferList, AudioDeviceIOProcID, AVAudioFormat, AVAudioPCMBuffer, Void, SystemAudioRecorder, UnsafePointer

### Community 9 - "NoteTaker"
Cohesion: 0.33
Nodes (5): Build & run, Features, First run, Layout, NoteTaker

### Community 12 - "SummaryProvider"
Cohesion: 0.14
Nodes (7): AVFoundation, CoreAudio, MicRecorder, AVAudioPCMBuffer, Bool, Void, Speech

### Community 13 - "MeetingFile"
Cohesion: 0.12
Nodes (21): Binding, Hashable, String, DetailTab, summary, transcript, LibraryView, MeetingFile (+13 more)

### Community 14 - "AudioSink"
Cohesion: 0.11
Nodes (11): AVAudioFile, EventHotKeyRef, Task, AudioSink, CaptureGate, AVAudioPCMBuffer, Bool, URL (+3 more)

### Community 15 - "ReminderCenter"
Cohesion: 0.15
Nodes (12): NSObject, Set, ReminderCenter, Never, String, Task, Void, UNNotification (+4 more)

## Knowledge Gaps
- **35 isolated node(s):** `PackageDescription`, `make-app.sh script`, `idle`, `preparing`, `recording` (+30 more)
  These have ≤1 connection - possible missing edges or undocumented components.
- **2 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `AppState` connect `AppState` to `View`, `SummaryProvider`, `TranscriptSegment`, `TranscriptionEngine`, `HotKeyCenter`, `SystemAudioRecorder`, `SummaryProvider`, `MeetingFile`, `AudioSink`, `ReminderCenter`?**
  _High betweenness centrality (0.480) - this node is a cross-community bridge._
- **Why does `LibraryView` connect `MeetingFile` to `AppState`, `View`?**
  _High betweenness centrality (0.112) - this node is a cross-community bridge._
- **Why does `SummaryProvider` connect `AppState` to `NoteTakerError`, `TranscriptSegment`, `MeetingFile`?**
  _High betweenness centrality (0.098) - this node is a cross-community bridge._
- **Are the 4 inferred relationships involving `AppState` (e.g. with `CaptureGate` and `MeetingStore`) actually correct?**
  _`AppState` has 4 INFERRED edges - model-reasoned connections that need verification._
- **What connects `PackageDescription`, `make-app.sh script`, `idle` to the rest of the system?**
  _35 weakly-connected nodes found - possible documentation gaps or missing edges._
- **Should `AppState` be split into smaller, more focused modules?**
  _Cohesion score 0.10084033613445378 - nodes in this community are weakly interconnected._
- **Should `TranscriptSegment` be split into smaller, more focused modules?**
  _Cohesion score 0.1225071225071225 - nodes in this community are weakly interconnected._