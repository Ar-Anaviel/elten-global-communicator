# How to file an issue

Use the dedicated EGK beta testing groups in Elten or GitHub Issues. Please do not send reports by private message. Replies to announcement threads receive much lower priority. If an issue already has a discussion in one place, link to it when adding information elsewhere.

Start by [searching open and closed issues](https://github.com/Ar-Anaviel/elten-global-communicator/issues?q=is%3Aissue). If you find the same problem, add what you learnt to that discussion. If you believe the behaviour exposes private data or compromises an account, [contact the maintainer privately](../SECURITY.md).

## Choose a form

Use [New issue](https://github.com/Ar-Anaviel/elten-global-communicator/issues/new/choose). Keep each issue about one problem or a closely related set of symptoms. Give it a specific title and select the affected part of EGK.

- **Bug report** covers something that fails or behaves incorrectly. Mark it as a regression if it used to work. A useful title might be “Telegram asks before playing a voice message when automatic playback is on”.
- **Behaviour change proposal** covers an existing feature that could work better. Describe the current behaviour, the change and who would benefit.
- **New feature** covers a capability EGK does not yet have. Explain the task you want to complete and how you would use it.

Write a short description in English if you can. A translation tool is fine. Check the result before posting. Include a text explanation even if a recording is necessary to demonstrate the problem.

## Make a bug reproducible

Include the EGK and Elten versions, operating system, service and connection method. Describe where you started, which keys you pressed, what you expected and what happened. Mention whether you can reproduce it every time. For a regression, give the last working version if you know it.

A short relevant excerpt from **EGK technical log** can help. Include the approximate time of the incident. Review the excerpt before sharing it. Remove names, message contents, private links, phone numbers, sign-in codes and other account details. Never attach credentials, session files or a complete profile.

## Follow the result

A milestone indicates when a report is due for consideration. It may change. If a change addresses your report, follow the linked commit or pull request. Once a build containing the change is available, repeat your original steps and reply in the same issue. Give the version you tested, your setup and the outcome. If it still fails, describe what remains. A successful retest helps the maintainer close the report.
