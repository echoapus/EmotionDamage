# Working rules for AGY write tasks (prepended to every AGY implement/fix prompt)

Why: on M1 the first AGY run spent 23 minutes on about 95 web searches about Apple APIs and wrote
no files. Writing itself works in the sandbox; the problem was the research loop. These rules fixed
it on the retry (files appeared within 2 minutes).

- Do NOT use web search or documentation lookups. First read `docs/apple-api-notes.md` (Apple API
  facts already collected for this project), then work from it and your own knowledge.
- Start writing files immediately, in the order the task lists them.
- Write each file completely with your file-editing tool before moving to the next. Do not stop to
  plan at length.
- Where you are not sure an Apple API exists or behaves as you assume, still write your best
  version and put a comment on that line starting with `// VERIFY:` explaining the doubt. The
  cross-reviewer and the M3 CI run will check them.
- Finish with a list of files written and every `// VERIFY:` item.
