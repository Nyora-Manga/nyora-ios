# TODO

Items noted during the 2.7.3 bug sweep (Task 11) that are non-trivial, unverifiable
without a provisioned build/simulator machine, or out of scope to fix in this pass.
No silent skips — tracked here per the sweep's fix-or-TODO policy.

## Pre-existing force-unwraps noted during reader code-path audit (low risk, not caused by 2.7.3)

- `iOS/UI/Reader/Views/ReaderTextViewController.swift:575` — `sections.last!` inside an
  `await MainActor.run` block when appending an inline chapter-transition view. Guarded by
  an earlier `guard !sections.isEmpty else { return }`-style check upstream, so believed safe
  today, but the force-unwrap itself offers no protection if that invariant ever changes.
  Consider replacing with a `guard let lastSection = sections.last else { return }`.

- `iOS/UI/Reader/Views/ReaderWebtoonPageNode.swift:44` — `(progressNode.view as? CircularProgressView)!`
  force-unwrap of an ASDisplayNode's backing view cast. Low risk (the node always vends this
  view type in practice) but a nil view during an unusual node lifecycle state would crash.
  Consider a safer fallback or an explicit precondition with a diagnostic message.

## Escalation: real build/test/manual-pass validation still required

This machine now has the iOS 26.5 SDK, and the full unsigned generic-device
`build-for-testing` gate succeeds. It still has no installed iOS Simulator runtime, and the
vendored engine has no simulator slice. **A real `xcodebuild test` run plus an on-device pass
through library, browse, reader, native Nyora backup, translation, and settings must happen on
a provisioned machine before this release ships.**
