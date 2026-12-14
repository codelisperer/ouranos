# Writing

The full writing rule. [`AGENTS.md`](../AGENTS.md) carries a short form and links here; read this
before writing a commit message, pull-request or issue text, a docstring, a comment, an ADR or
documentation.

Write prose that is plain and matter-of-fact. This covers commit messages, pull request
titles and bodies, issue text, docstrings, comments, ADRs and documentation.

- Say what happened and what to do about it. Do not compress an explanation into a phrase
  built to be memorable.
- No aphorisms, no metaphors, no clever one-liners. If a sentence needs its own explanation
  to be understood, replace it with the explanation.
- A title or heading states the change in ordinary words. Write "every check count records
  the commit and the CI leg it came from", not "a count carries the commit it was measured
  at, and the leg it claims".
- Do not define something by what it is not. "The Windows path that is not build-libuv's"
  makes a reader learn the other thing first.
- Do not use a term the reader has to look up when a plain word exists.
- Length is not the problem. A longer sentence that says the whole thing beats a short one
  that has to be decoded.

**Why this keeps happening.** Right after working on something, compressed phrasing feels
precise, because the thing being compressed is still in your head. It is not in the reader's
head. The maintainer reads this weeks or months later with none of that context, and so will
you.

Three real examples from one day, each written by someone who had just been corrected about
exactly this: "a check that exists is not a check that runs, and the call is the half that
goes missing"; "a report is a surface with paths, and the path that runs when everything is
fine proves nothing"; "the updater's visible half — a poller that does not delete itself".
Each was replaced with a plain sentence that said more.

Two people close to the same work agreeing that a phrase is clear is not evidence that it is.
