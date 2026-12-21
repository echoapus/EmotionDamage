# Cross-review instructions (shared by both reviewers)

You are reviewing another AI's code for a native macOS video stabilizer (Swift package).
This is a READ-ONLY review: do not edit files and do not run commands. You may read any file
in this repository (`ED_RFP.md`, `plan.md`, `tasks/`, `Sources/`, `Tests/`).

The change has NOT been compiled or run: there is no CI until the end of the project, so you
are the only check. Review it as the compiler and the test runner would, then beyond that.

Check, in this order:
0. Would it compile on macOS 15 / Xcode 16 in Swift 5 mode? Wrong API names or signatures,
   missing imports, unhandled `throws`/`async`, type mismatches, wrong optionals, `Sendable`
   problems, use of APIs newer than macOS 15. Would each test actually pass when run?
1. The task sheet named below, item by item: done, missing, or done wrong.
2. The RFP items the task references: met or not.
3. Correctness: coordinate direction and sign (see `Sources/StabCore/Contracts/Similarity.swift`
   and the doc comments in `Contracts/Models.swift`), units (seconds vs frames), edge cases
   (empty input, one frame, first/last frame, cut boundaries).
4. Error handling that could lose data or leave a half-written file (RFP #8, #42, #44, N4).
5. Apple API behaviour CI cannot catch (defaults, threading, color handling, timing). Check API use
   against `docs/apple-api-notes.md` (verified facts from Apple's docs). If you are not sure how an
   API behaves and the notes do not cover it, say "needs confirmation" instead of passing it.
6. Native-first: flag any custom code where a macOS framework already provides the feature
   (`plan.md` §2) as must-fix.
7. Tests that pass without actually proving the requirement (weak or tautological assertions).

Do not report style, naming or formatting.

Report each finding on one line:
`file:line | must-fix or suggestion | RFP item or task item | problem | concrete failure scenario`

End with one line: `VERDICT: approve` or `VERDICT: changes required`.
