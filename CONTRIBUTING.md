# Contributing to imessage-unsent

Start with the [roadmap](https://github.com/tyhallcsu/imessage-unsent/issues/26), [existing issues](https://github.com/tyhallcsu/imessage-unsent/issues) and [scope of use](SECURITY.md). For vulnerabilities use the [private reporting process](SECURITY.md#reporting-a-vulnerability).

## Reproduce without personal data

Use invented messages and identifiers in a temporary fixture. Never submit real conversations, device paths, contact details, database files, archives or tokens, even in a closed issue. Describe the operating system, component and release or commit. Report expected and observed behavior with only the minimum synthetic example.

## Propose a change

1. Link an issue and create a focused branch from current main. Follow the [branch, identity and test conventions](AGENTS.md).
2. Preserve the read-only boundary around live Messages data. Include a regression test for a behavior change. Changes requiring ethics review need a second human reviewer.
3. Run the relevant [local checks](AGENTS.md#test-commands). Review staged paths and the full diff for private material before pushing.
4. In the PR, identify the issue, verification performed, any skipped checks and remaining limitations. Wait for green CI before squash merging.
