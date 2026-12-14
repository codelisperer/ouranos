# Issues, pull requests and the CHANGELOG

The full rules for text posted to GitHub. [`AGENTS.md`](../AGENTS.md), under "Tasks, identity,
confidentiality", keeps one line for each and links here. Read this before filing an issue,
opening or merging a pull request, or writing a CHANGELOG entry.

- **Details from an app's own repository stay in that repository, even for the maintainer's
  own apps.** Issue and pull-request text here states framework facts: what passed, what was
  measured, what the framework did. Commit hashes, build commands, file paths, test output and
  checksums from an app's repository go in that app's own issues. Editing a comment does not
  remove what it said, because GitHub shows its edit history, so write the public text this
  way the first time. The maintainer ruled this on 2026-09-30, about two build reports on
  #332 that carried two apps' commit hashes, commands, paths and checksums.
- **Private names are checked on every commit and every push.** `.githooks/commit-msg` checks
  the message, `.githooks/pre-commit` checks added lines and new file paths, and
  `.githooks/pre-push` checks every commit, branch name and tag about to leave the machine,
  including commits made with `git am`, `cherry-pick`, `rebase` or `--no-verify`. The list is
  the file `git config ouranos.privateNames` names, or else `.private-names` (gitignored) in
  the main checkout. On each of the maintainer's machines, set it once with
  `git config --global ouranos.privateNames <path>`: that covers every clone and worktree on
  the machine, and a missing or empty list then refuses commits instead of skipping the
  check. The list must end with a newline; one whose last line has none is refused, because
  `wc -l` does not count that line (#1328). A refusal gives locations and the number of entries
  in the list, never the matching text, so it is safe to quote. The hooks cannot see
  pull-request text, issues or comments; the rule above is the only guard there. Details:
  `.githooks/private-names.sh`.
- **Post issue and PR text from a file, because backticks inside a double-quoted shell body are
  command substitution.** `--body "… \`foo\` …"` runs every inline code span as a command and
  substitutes empty, which deletes the span, leaves grammatical prose behind and exits 0. Safe:
  `-F body=@file`, a single-quoted body, or `$(cat <<'EOF' … EOF)` with **the delimiter quoted**.
  Eaten: a bare double-quoted body, or `$(cat <<EOF … EOF)` unquoted, which fails exactly as
  badly while looking safe. bash and zsh behave identically, so changing shell is not a defence.
  The signature of a deletion is a **doubled space** where the span closed up, which is greppable
  in published text; the absence itself is not. Three symbol names were removed from a #160
  comment this way and the paragraph still scanned as prose.
- **A closing keyword closes the issue number right after it, whatever the rest of the
  sentence says, and only that one.** When a pull request merges, GitHub closes every issue
  whose number directly follows `close`, `closes`, `closed`, `fix`, `fixes`, `fixed`,
  `resolve`, `resolves` or `resolved` in the pull-request body or in a merged commit message.
  It does not read the words around them. "This does not close #161" in #179's body closed
  #161 when #179 merged, and #161 had to be reopened. The keyword also covers only the first
  number of a list: a body reading "Closes #A and #B" closes A and leaves B open, which kept
  pre-publication issue 448 open for a month after its fix merged. To mention an issue without
  closing it, write "part of #N" or "step one of #N". To close several, repeat the keyword
  for each one. Before merging, `gh pr view <N> --json closingIssuesReferences` lists the
  issues GitHub has linked for closing; compare it with what the pull request is meant to
  close. After the merge, read the state of every issue the pull request names, because a
  keyword in a commit message can close an issue that list did not show.
- **A change an app can see gets an entry in [`CHANGELOG.md`](../CHANGELOG.md), under
  Unreleased.** The entry names the behaviour, plus the symbols, settings, tables and files an
  app would search its own code and notes for. Write "`make-db-auth` refuses to start unless the
  role-event log table exists", not "auth-db: check the log at construction". Without an entry
  like this, an app that wrote down a workaround gets no signal when the workaround stops being
  needed, and the note turns into a false statement (#145). When the hub tags a release, the
  Unreleased entries become that release's section, and apps pin the tag.
